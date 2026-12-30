import Foundation
import AVFoundation
import ScrcpyCore

final class AudioBridge {
    var onPCM: ((Data) -> Void)?
    var onFailure: ((String, Bool) -> Void)?

    private let queue = DispatchQueue(label: "scrcpy.audio", qos: .userInitiated)
    private var engine: AVAudioEngine?, player: AVAudioPlayerNode?, decoder: AudioStreamDecoder?, microphone: AVAudioConverter?
    private var codecName = "aac"
    private var generation = 0
    private var playback = false, recording = false, queued = 0, installedTap = false
    private var keepAlive = false
    private var lastRestartAttempt: CFAbsoluteTime = 0
    private var observers: [NSObjectProtocol] = []
    private let pcm = AudioStreamDecoder.outputFormat
    private static let maxQueuedFrames = 4

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .ended {
                self.queue.async { [weak self] in self?.restartEngineIfNeeded() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable, .override, .wakeFromSleep, .noSuitableRouteForCategory, .routeConfigurationChange:
                self.queue.async { [weak self] in self?.restartEngineIfNeeded() }
            default:
                break
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Sets the active scrcpy audio stream codec (`"raw"`, `"opus"`, or `"aac"`), resetting the decoder cleanly.
    func setCodec(_ codec: String) {
        let normalized = codec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        queue.async { [self] in
            guard normalized != codecName || decoder == nil else { return }
            codecName = normalized
            decoder = try? AudioStreamDecoder(codec: normalized)
            generation += 1
            queued = 0
            if let engine, engine.isRunning, let player, playback {
                player.stop()
                player.play()
            }
        }
    }

    func configure(playback: Bool, microphone: Bool) {
        queue.async { [self] in
            guard playback != self.playback || microphone != recording else { return }
            self.playback = playback
            self.recording = microphone
            rebuildAudioGraph()
        }
    }

    private func restartEngineIfNeeded() {
        guard playback || recording else { return }
        rebuildAudioGraph()
    }

    private func rebuildAudioGraph() {
        teardown()
        guard playback || recording || keepAlive else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                recording ? .playAndRecord : .playback,
                mode: recording ? .videoChat : .default,
                options: recording ? [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP] : []
            )
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.008)
            try session.setActive(true)
            guard playback || recording else { return } // PiP keep-alive only: keep session active without building engine

            let engine = AVAudioEngine(), player = AVAudioPlayerNode()
            self.engine = engine; self.player = player
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: pcm)
            if recording {
                let input = engine.inputNode, source = input.outputFormat(forBus: 0)
                guard source.sampleRate > 0,
                      let destination = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
                      let converter = AVAudioConverter(from: source, to: destination) else {
                    throw NSError(domain: "Microphone", code: 1)
                }
                self.microphone = converter
                input.installTap(onBus: 0, bufferSize: 1024, format: source) { [weak self] buffer, _ in
                    guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: 4096) else { return }
                    var delivered = false, error: NSError?
                    let status = converter.convert(to: output, error: &error) { _, state in
                        if delivered { state.pointee = .noDataNow; return nil }
                        delivered = true; state.pointee = .haveData; return buffer
                    }
                    guard status != .error, let samples = output.int16ChannelData?.pointee, output.frameLength > 0 else { return }
                    let data = Data(bytes: samples, count: Int(output.frameLength) * 2)
                    for offset in stride(from: 0, to: data.count, by: 4096) {
                        self?.onPCM?(data.subdata(in: offset..<min(data.count, offset + 4096)))
                    }
                }
                installedTap = true
            }
            try engine.start()
            if playback { player.play() }
        } catch {
            onFailure?(error.localizedDescription, recording)
            teardown()
        }
    }

    private var silence: AVAudioPlayer?
    /// iOS suspends a background app unless it plays audio; looped silence, mixed with other apps, keeps the phone
    /// connection up while the iPad is in another app. Main thread only.
    /// Returns an error message if it could not start.
    @discardableResult func playSilence(_ on: Bool) -> String? {
        // ponytail: main thread, not `queue`; keyboard-and-mouse-only never configures playback or the microphone, so nothing races it.
        guard on else { silence?.stop(); silence = nil; return nil }
        guard silence == nil else { return nil }
        // One second of 8 kHz 16-bit mono zeros as a WAV.
        var wav = Data("RIFF".utf8); let samples = 16000
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        le(UInt32(36 + samples)); wav.append(contentsOf: Data("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))
        le(UInt32(8000)); le(UInt32(16000)); le(UInt16(2)); le(UInt16(16)); wav.append(contentsOf: Data("data".utf8)); le(UInt32(samples))
        wav.append(Data(count: samples))
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers); try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(data: wav); player.numberOfLoops = -1
            guard player.play() else { return "Background keep-alive did not start" }
            silence = player; return nil
        } catch { return error.localizedDescription }
    }

    func setKeepAlive(_ value: Bool) {
        queue.async { [self] in
            guard value != keepAlive else { return }
            keepAlive = value
            if value {
                guard !playback && !recording else { return }
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playback); try session.setActive(true)
                } catch { onFailure?(error.localizedDescription, false) }
            } else if !playback && !recording {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func consume(_ data: Data, configuration: Bool) {
        queue.async { [self] in
            guard playback else { return }
            if engine?.isRunning != true {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastRestartAttempt >= 1.0 {
                    lastRestartAttempt = now
                    rebuildAudioGraph()
                }
            }
            guard let engine, engine.isRunning, let player else { return }
            do {
                if decoder == nil {
                    decoder = try AudioStreamDecoder(codec: codecName)
                }
                guard let decoder, let output = try decoder.decode(data, configuration: configuration), output.frameLength > 0 else { return }

                // Trim stale queued frames if Wi-Fi jitter pushes latency past 4 frames, preventing permanent drift.
                if queued > Self.maxQueuedFrames {
                    generation += 1
                    player.stop()
                    queued = 0
                    player.play()
                } else if !player.isPlaying {
                    player.play()
                }

                queued += 1
                let scheduledGeneration = generation
                player.scheduleBuffer(output) { [weak self] in
                    self?.queue.async {
                        guard let self, self.generation == scheduledGeneration else { return }
                        self.queued = max(0, self.queued - 1)
                    }
                }
            } catch {
                onFailure?(error.localizedDescription, false)
            }
        }
    }

    private func teardown() {
        generation += 1
        if installedTap { engine?.inputNode.removeTap(onBus: 0) }; installedTap = false
        player?.stop(); engine?.stop(); engine = nil; player = nil; microphone = nil; queued = 0
        // Preserve the stream decoder across route changes; the remote stream is
        // unchanged and need not resend its initial configuration packet.
    }

    func stop() {
        queue.async { [self] in
            playback = false; recording = false; teardown(); decoder = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
