import Foundation

#if DEBUG
/// Keep the last display commands locally, so a reported failure can be inspected without restarting the app.
public enum DisplayControlTrace {
    private static let lock = NSLock()
    public static func record(_ event: String) {
        lock.withValue {
            let key = "debug.displayControlTrace", defaults = UserDefaults.standard
            var entries = defaults.stringArray(forKey:key) ?? []
            entries.append(ISO8601DateFormatter().string(from:Date()) + " " + event)
            defaults.set(Array(entries.suffix(32)),forKey:key)
            print("[scrcpy-display] " + event); fflush(stdout)
        }
    }
}
#endif

public final class ScrcpySession {
    public var onStatus: ((String) -> Void)?
    public var onReady: ((String) -> Void)?
    public var onSize: ((Int, Int) -> Void)?
    public var onVideo: ((VideoFrame) -> Void)?
    public var onAudio: ((Data, Bool) -> Void)?
    public var onWarning: ((String) -> Void)?
    public var onFailure: ((Error) -> Void)?
    public var onSettingFailed: ((String) -> Void)?
    private let lock = NSLock()
    private var profile: Profile
    private let clientName: String
    private let identity: AdbIdentity
    private let serverURL: URL, microphoneURL: URL
    private var connection: AdbConnection?, control: AdbStream?, settings: RemoteSettings?
    private var videoShell: AdbStream?, audioShell: AdbStream?, audioStream: AdbStream?, microphoneShell: AdbStream?, microphoneStream: AdbStream?
    private var closing = false, panelOff = false, connected = false, rendered = false, microphoneUploaded = false
    private var audioEpoch = 0, microphoneEpoch = 0, controlPending = 0, micPending = 0
    // Second, control-only server on the phone's own display (0): mouse and keys cross over to it from DeX.
    private var phone: AdbStream?, phoneShell: AdbStream?, phoneLink: AdbConnection?
    private enum PhoneItem { case raw(Data), mouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int) }
    private var phoneItems: [PhoneItem] = [], phoneDraining = false
    /// Called when the phone-screen channel goes away mid-session (its server died or a write failed).
    public var onPhoneClosed: (() -> Void)?
    private let phoneQueue = DispatchQueue(label: "scrcpy.phone")
    private var audioQueue = DispatchQueue(label: "scrcpy.audio.settings"), micQueue = DispatchQueue(label: "scrcpy.mic.settings")
    private let controlQueue = DispatchQueue(label: "scrcpy.control"), pcmQueue = DispatchQueue(label: "scrcpy.mic.pcm")
    private let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    private var serverPath: String { "/data/local/tmp/scrcpy-ios-\(id).jar" }
    private var videoPath: String { "/data/local/tmp/scrcpy-ios-video-\(id).jar" }
    private var micPath: String { "/data/local/tmp/scrcpy-ios-mic-\(id).jar" }
    private var lastLandscape = false
    public init(profile: Profile, identity: AdbIdentity, serverURL: URL, microphoneURL: URL, clientName: String = "scrcpy-ios") throws {
        self.clientName=clientName
        try profile.validate(); var safe = profile; safe.forwardMic = profile.forwardMic && !profile.viewOnly
        // `wm user-rotation` would rotate the phone's own panel, not the DeX display.
        if profile.desktop || profile.inputOnly { safe.syncRotation = false }
        // Keyboard-and-mouse-only sessions run no video or audio server, just the phone-screen input server.
        if profile.inputOnly { safe.forwardAudio = false; safe.forwardMic = false }
        self.profile = safe; self.identity = identity; self.serverURL = serverURL; self.microphoneURL = microphoneURL
    }
    private var active: Bool { lock.withValue { !closing } }
    public func start() {
        Thread.detachNewThread { [self] in
            do { try run() } catch { fail(error) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self else { return }; if self.lock.withValue({ !self.rendered && !self.closing }) { self.fail(ScrcpyError.message("Timed out waiting for remote video")) }
        }
    }
    private func owned(_ command: String) -> String {
        command + " </dev/null & child=$!; trap 'kill \"$child\" 2>/dev/null; wait \"$child\" 2>/dev/null' EXIT; trap 'exit' HUP INT TERM; while IFS= read -r stop; do [ \"$stop\" = q ] && break; done"
    }
    private func drain(_ shell: AdbStream, name: String) {
        Thread.detachNewThread { [weak self] in
            do { while self?.active == true { let bytes = try shell.readChunk(); let text = String(decoding: bytes, as: UTF8.self)
                #if DEBUG
                if name == "Video" && (text.lowercased().contains("display") || text.contains("ERROR")) { DisplayControlTrace.record("server: \(text.trimmingCharacters(in:.whitespacesAndNewlines))") }
                #endif
                if text.contains("ERROR") { self?.onWarning?("\(name): \(text.prefix(400))") } } } catch { }
        }
    }
    private func run() throws {
        let profile = lock.withValue { self.profile }
        onStatus?("Connecting to ADB · allow debugging on Android")
        let adb = try AdbConnection(host: profile.host, port: profile.port, identity: identity, clientName: clientName, proxy: profile.proxy)
        try lock.withValue { guard !closing else { throw ScrcpyError.message("Cancelled") }; connection = adb }
        adb.onClose = { [weak self] error in self?.fail(error) }
        try adb.connect(); guard active else { return }
        onStatus?("Preparing remote services")
        let remote = try RemoteSettings(connection: adb, serverPath: serverPath, videoPath: videoPath, micPath: micPath, warning: { [weak self] in self?.onWarning?($0) }, failure: { [weak self] in self?.fail($0) })
        lock.withValue { settings = remote }; guard active else { remote.cancel(); return }
        remote.send(profile.stayAwake ? "w1" : "w0")
        if profile.syncRotation && !profile.viewOnly { remote.send(lock.withValue { lastLandscape } ? "1" : "0") }
        let server = try Data(contentsOf: serverURL)
        try push(adb, path: serverPath, data: server)
        // scrcpy cleanup unlinks its own JAR. Keep audio's copy available for later toggles.
        try push(adb, path: videoPath, data: server)
        guard active else { return }
        if profile.inputOnly {
            guard !profile.viewOnly else { throw ScrcpyError.message("Keyboard and mouse only needs control; turn off View only") }
            startPhone(); return  // ready once the phone-input server answers
        }
        // The high bit is reserved by scrcpy's scid parser.
        let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
        let command = "CLASSPATH=\(videoPath) app_process / com.genymobile.scrcpy.Server 5.0.1 scid=\(scid) tunnel_forward=true audio=false video=true cleanup=true clipboard_autosync=false power_on=true max_size=\(profile.maxSize) video_bit_rate=\(profile.bitrate * 1000000) max_fps=\(profile.fps) video_codec=\(profile.codec) control=\(!profile.viewOnly) stay_awake=false" + (profile.desktop ? " max_size=0 new_display=\(profile.desktopSize) flex_display=true keep_active=true screen_off_timeout=86400000" : "")
        let shell = try adb.open("shell:" + owned(command)); lock.withValue { videoShell = shell }; drain(shell, name: "Video")
        let video = try openSocket(adb, name: "scrcpy_" + scid)
        guard try video.read(1)[0] == 0 else { throw ScrcpyError.message("Invalid video handshake") }
        if !profile.viewOnly {
            let channel = try adb.open("localabstract:scrcpy_" + scid)
            lock.withValue { control = channel }
            // keep_active only reaches the DeX display group, so screen_off_timeout (restored by scrcpy on exit) keeps the phone itself
            // from timing out and locking; scrcpy keeps the panel off; the watchdog covers fold/power sleep.
            // Started before the first frame, because a phone that is already asleep never sends one.
            if profile.desktop { setDisplayPower(false); watchSleep(); startPhone() }
            Thread.detachNewThread { [weak self] in do { while self?.active == true { _ = try channel.readChunk() } } catch { if self?.active == true { self?.fail(error) } } }
        }
        let name = String(decoding: try video.read(64), as: UTF8.self).replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let codec = try video.read(4).uint32BE()
        guard codec == 0x68323634 || codec == 0x68323635 else { throw ScrcpyError.message("Unsupported video codec") }
        let epochs = lock.withValue { () -> (Int, Int) in connected = true; return (audioEpoch, microphoneEpoch) }
        audioQueue.async { [weak self] in self?.updateAudio(epoch: epochs.0) }
        micQueue.async { [weak self] in self?.updateMicrophone(epoch: epochs.1) }
        onStatus?("Receiving \(name)")
        while active {
            let header = try video.read(12), flags = header.uint64BE(), count = header.uint32BE(8)
            if flags & (1 << 63) != 0 {
                let width = Int(header.uint32BE(4)), height = Int(count)
                guard width > 0 && height > 0 && width <= 16384 && height <= 16384 else { throw ScrcpyError.message("Invalid video dimensions") }
                onSize?(width, height); continue
            }
            guard count > 0 && count <= 16 * 1024 * 1024 else { throw ScrcpyError.message("Invalid video frame") }
            let frame = VideoFrame(bytes: try video.read(Int(count)), pts: flags & ((1 << 61) - 1), config: flags & (1 << 62) != 0, keyframe: flags & (1 << 61) != 0)
            onVideo?(frame)
            if !frame.config && lock.withValue({ !rendered }) {
                lock.withValue { rendered = true }; onReady?(name)
            }
        }
    }
    private func startPhone() {
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            var shell: AdbStream?, stream: AdbStream?, started = false
            do {
                // Its own TCP connection: each write waits for the phone's acknowledgement, and on the shared
                // connection those queue behind video frames, which made the cursor lag.
                let profile = self.lock.withValue { self.profile }
                let adb = try AdbConnection(host: profile.host, port: profile.port, identity: self.identity, clientName: self.clientName, proxy: profile.proxy)
                guard self.lock.withValue({ () -> Bool in guard !self.closing else { return false }; self.phoneLink = adb; return true }) else { adb.close(); return }
                try adb.connect()
                // serverPath, not videoPath: the DeX server's cleanup=true deletes its own JAR.
                let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
                shell = try adb.open("shell:" + self.owned("CLASSPATH=\(self.serverPath) app_process / com.genymobile.scrcpy.Server 5.0.1 scid=\(scid) tunnel_forward=true video=false audio=false control=true cleanup=false power_on=false clipboard_autosync=false send_device_meta=false"))
                self.drain(shell!, name: "Phone")
                stream = try self.openSocket(adb, name: "scrcpy_" + scid)
                guard try stream!.read(1)[0] == 0 else { throw ScrcpyError.message("Invalid phone handshake") }
                try stream!.write(Control.uhidMouseCreate())
                let kept = self.lock.withValue { () -> Bool in guard !self.closing else { return false }; self.phone = stream; self.phoneShell = shell; return true }
                guard kept else { shell?.close(); stream?.close(); return }
                started = true
                if profile.inputOnly { self.lock.withValue { self.connected = true; self.rendered = true }; self.onReady?("Keyboard and mouse") }
                while self.active { _ = try stream!.readChunk() }
            } catch {
                // A keyboard-and-mouse-only session is nothing without this channel, so its startup errors end it.
                if self.active && !started && self.lock.withValue({ self.profile.inputOnly }) { self.fail(error) }
                else if self.active { self.onWarning?("Phone input unavailable: \(error.localizedDescription)") }
            }
            shell?.close(); stream?.close()
            self.dropPhone()
        }
    }
    private func dropPhone() {
        let (streams, link) = lock.withValue { () -> ([AdbStream], AdbConnection?) in
            defer { phone = nil; phoneShell = nil; phoneLink = nil }; return ([phone, phoneShell].compactMap { $0 }, phoneLink)
        }
        streams.forEach { $0.close() }; link?.close()
        guard !streams.isEmpty, active else { return }
        onPhoneClosed?()
        // Without its input server a keyboard-and-mouse-only session has nothing left to do.
        if lock.withValue({ profile.inputOnly }) { fail(ScrcpyError.message("Phone input stopped")) }
    }
    /// While the phone screen has the keyboard: attach a virtual hardware keyboard and turn off "show on-screen keyboard
    /// with a physical keyboard" (restored by RemoteSettings, also on exit).
    public func setPhoneKeyboard(_ on: Bool) {
        sendPhone(on ? Control.uhidKeyboardCreate() : Control.uhidDestroy(id: 3))
        lock.withValue { closing ? nil : settings }?.send(on ? "k1" : "k0")
    }
    public var phoneReady: Bool { lock.withValue { phone != nil && !closing } }
    /// Key and control messages for the phone screen, in order with the mouse reports.
    public func sendPhone(_ bytes: Data) { enqueuePhone(.raw(bytes)) }
    /// Each ADB write waits for the phone's acknowledgement, so mouse moves that pile up meanwhile merge into the last
    /// queued report; a button change or any other message in between starts a new one, keeping clicks and keys in order.
    public func phoneMouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int = 0) { enqueuePhone(.mouse(buttons: buttons, dx: dx, dy: dy, wheel: wheel)) }
    private func enqueuePhone(_ item: PhoneItem) {
        let start = lock.withValue { () -> Bool in
            guard !closing, phone != nil else { return false }
            if case let .mouse(b, dx, dy, w) = item, case let .mouse(lb, ldx, ldy, lw)? = phoneItems.last, lb == b {
                phoneItems[phoneItems.count - 1] = .mouse(buttons: b, dx: ldx + dx, dy: ldy + dy, wheel: lw + w)
            } else {
                guard phoneItems.count < 512 else { return false }  // ponytail: drops when the link stalls; the 15 s write timeout then drops the channel
                phoneItems.append(item)
            }
            guard !phoneDraining else { return false }; phoneDraining = true; return true
        }
        if start { phoneQueue.async { [weak self] in self?.drainPhone() } }
    }
    private func drainPhone() {
        while let (stream, item) = lock.withValue({ () -> (AdbStream, PhoneItem)? in
            guard let phone, !phoneItems.isEmpty else { phoneDraining = false; phoneItems.removeAll(); return nil }
            return (phone, phoneItems.removeFirst())
        }) {
            let bytes: Data
            switch item {
            case .raw(let data): bytes = data
            case let .mouse(b, dx, dy, w): bytes = Control.uhidMouse(buttons: b, dx: dx, dy: dy, wheel: w)
            }
            do { try stream.write(bytes) } catch { dropPhone() }
        }
    }
    private func openSocket(_ adb: AdbConnection, name: String) throws -> AdbStream {
        for _ in 0..<100 {
            guard active else { throw ScrcpyError.message("Cancelled") }
            if let stream = try? adb.open("localabstract:" + name, timeout: 1) { return stream }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw ScrcpyError.message("Remote service did not create its socket")
    }
    private func push(_ adb: AdbConnection, path: String, data: Data) throws {
        guard active else { throw ScrcpyError.message("Cancelled") }
        let sync = try adb.open("sync:"); defer { sync.close() }
        func chunk(_ tag: String, _ bytes: Data) throws { var out = Data(tag.utf8); out.appendLE(UInt32(bytes.count)); out += bytes; try sync.write(out) }
        try chunk("SEND", Data((path + ",33216").utf8))
        let limit = min(65528, adb.maxData - 8)
        for start in stride(from: 0, to: data.count, by: limit) { guard active else { throw ScrcpyError.message("Cancelled") }; try chunk("DATA", data.subdata(in: start..<min(data.count, start + limit))) }
        var done = Data("DONE".utf8); done.appendLE(UInt32(Date().timeIntervalSince1970)); try sync.write(done)
        let answer = try sync.read(8)
        guard String(decoding: answer.prefix(4), as: UTF8.self) == "OKAY" else { throw ScrcpyError.message("Remote service upload failed") }
    }
    public func send(_ bytes: Data) {
        let accepted = lock.withValue { () -> Bool in guard !closing, !profile.viewOnly, control != nil else { return false }; controlPending += 1; return controlPending <= 256 }
        guard accepted else { if lock.withValue({ controlPending > 256 }) { fail(ScrcpyError.message("Control queue congested")) }; return }
        controlQueue.async { [weak self] in
            guard let self else { return }; defer { self.lock.withValue { self.controlPending -= 1 } }
            do { try self.lock.withValue { self.control }?.write(bytes) } catch { self.fail(error) }
        }
    }
    public func key(_ code: UInt32, meta: UInt32 = 0) { send(Control.chord(code, meta: meta)) }
    public func paste(_ text: String) throws { send(try Control.paste(text)) }
    public func expandNotifications() { send(Data([5])) }
    /// Folding the phone or pressing power still puts it to sleep, which stops DeX. Every 4 s, wake it and
    /// re-apply panel-off in one batch: a no-op while awake, and the panel never lights when it was asleep.
    private func watchSleep() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.active else { return }
            // Check panelOff on the control queue so a "Screen on" queued just before can't be undone.
            self.controlQueue.async { [weak self] in
                guard let self, let control = self.lock.withValue({ self.panelOff && !self.closing ? self.control : nil }) else { return }
                do { try control.write(Control.chord(224) + Control.displayPower(false)) } catch { self.fail(error) }
            }
            self.watchSleep()
        }
    }
    public func setDisplayPower(_ on: Bool) {
        lock.withValue { panelOff = !on }
        #if DEBUG
        DisplayControlTrace.record("request on=\(on)")
        #endif
        send(on ? Control.wakeDisplay() : Control.displayPower(false))
    }
    public func resizeDisplay(width: Int, height: Int) { if lock.withValue({ profile.desktop }) { send(Control.resizeDisplay(width: width, height: height)) } }
    public func pressPowerKey() { lock.withValue { panelOff = false }; send(Control.powerKey()) }
    public func expandSettings() { send(Data([6])) }
    public func orientation(landscape: Bool) {
        let remote = lock.withValue { () -> RemoteSettings? in lastLandscape = landscape; return !closing && profile.syncRotation && !profile.viewOnly && !profile.desktop && !profile.inputOnly ? settings : nil }
        remote?.send(landscape ? "1" : "0")
    }
    public func setSyncRotation(_ value: Bool) {
        let tuple = lock.withValue { () -> (RemoteSettings?, Bool) in profile.syncRotation = value; return (!closing && !profile.viewOnly && !profile.desktop && !profile.inputOnly ? settings : nil, lastLandscape) }
        tuple.0?.send(value ? (tuple.1 ? "1" : "0") : "r")
    }
    public func rotate(right: Bool) { lock.withValue { !closing && !profile.viewOnly && !profile.desktop && !profile.inputOnly ? settings : nil }?.send(right ? "R" : "L") }
    public func setAwake(_ value: Bool) { let remote = lock.withValue { () -> RemoteSettings? in profile.stayAwake = value; return !closing ? settings : nil }; remote?.send(value ? "w1" : "w0") }
    public func setAudio(_ value: Bool) {
        let epoch = lock.withValue { () -> Int in profile.forwardAudio = value && !profile.inputOnly; audioEpoch += 1; return audioEpoch }
        audioQueue.async { [weak self] in self?.updateAudio(epoch: epoch) }
    }
    private func updateAudio(epoch: Int) {
        guard lock.withValue({ !closing && connected && audioEpoch == epoch }) else { return }
        let old = lock.withValue { () -> (AdbStream?, AdbStream?) in let pair = (audioShell, audioStream); audioShell = nil; audioStream = nil; return pair }
        try? old.0?.write(Data("q\n".utf8)); old.0?.close(); old.1?.close()
        guard let adb = lock.withValue({ !closing && connected && profile.forwardAudio && audioEpoch == epoch ? connection : nil }) else { return }
        var shell: AdbStream?, stream: AdbStream?
        do {
            let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
            shell = try adb.open("shell:" + owned("CLASSPATH=\(serverPath) app_process / com.genymobile.scrcpy.Server 5.0.1 scid=\(scid) tunnel_forward=true video=false audio=true audio_codec=aac control=false cleanup=false send_device_meta=false"))
            drain(shell!, name: "Audio"); stream = try openSocket(adb, name: "scrcpy_" + scid)
            let committed = lock.withValue { () -> Bool in guard !closing && audioEpoch == epoch && profile.forwardAudio else { return false }; audioShell = shell; audioStream = stream; return true }
            guard committed else { shell?.close(); stream?.close(); return }
            let input = stream!
            Thread.detachNewThread { [weak self] in
                do {
                    guard try input.read(1)[0] == 0, try input.read(4).uint32BE() == 0x00616163 else { throw ScrcpyError.message("Remote audio requires Android 11+ and an unlocked device") }
                    while self?.audioCurrent(epoch) == true {
                        let header = try input.read(12), length = header.uint32BE(8)
                        guard length > 0 && length <= 1024 * 1024 else { throw ScrcpyError.message("Invalid audio frame") }
                        let bytes = try input.read(Int(length)); if self?.audioCurrent(epoch) == true { self?.onAudio?(bytes, header.uint64BE() & (1 << 62) != 0) }
                    }
                } catch { self?.audioFailed(error, epoch: epoch) }
                input.close()
            }
        } catch {
            shell?.close(); stream?.close()
            audioFailed(error, epoch: epoch)
        }
    }
    public var audioEnabled: Bool { lock.withValue { profile.forwardAudio } }
    public var microphoneEnabled: Bool { lock.withValue { profile.forwardMic } }
    private func audioFailed(_ error: Error, epoch: Int) {
        let next = lock.withValue { () -> Int? in guard !closing && audioEpoch == epoch && profile.forwardAudio else { return nil }; profile.forwardAudio = false; audioEpoch += 1; return audioEpoch }
        guard let next else { return }; onWarning?(error.localizedDescription); onSettingFailed?("audio")
        audioQueue.async { [weak self] in self?.updateAudio(epoch: next) }
    }
    private func microphoneFailed(_ error: Error, epoch: Int) {
        let next = lock.withValue { () -> Int? in guard !closing && microphoneEpoch == epoch && profile.forwardMic else { return nil }; profile.forwardMic = false; microphoneEpoch += 1; return microphoneEpoch }
        guard let next else { return }; onWarning?(error.localizedDescription); onSettingFailed?("microphone")
        micQueue.async { [weak self] in self?.updateMicrophone(epoch: next) }
    }
    private func audioCurrent(_ epoch: Int) -> Bool { lock.withValue { !closing && profile.forwardAudio && audioEpoch == epoch } }
    public func setMicrophone(_ value: Bool) {
        let epoch = lock.withValue { () -> Int in profile.forwardMic = value && !profile.viewOnly && !profile.inputOnly; microphoneEpoch += 1; return microphoneEpoch }
        micQueue.async { [weak self] in self?.updateMicrophone(epoch: epoch) }
    }
    private func updateMicrophone(epoch: Int) {
        guard lock.withValue({ !closing && connected && microphoneEpoch == epoch }) else { return }
        let old = lock.withValue { () -> (AdbStream?, AdbStream?) in let pair = (microphoneShell, microphoneStream); microphoneShell = nil; microphoneStream = nil; return pair }
        old.1?.close(); old.0?.close()
        guard let adb = lock.withValue({ !closing && connected && profile.forwardMic && microphoneEpoch == epoch ? connection : nil }) else { return }
        var shell: AdbStream?, stream: AdbStream?
        do {
            if !lock.withValue({ microphoneUploaded }) { try push(adb, path: micPath, data: Data(contentsOf: microphoneURL)); lock.withValue { microphoneUploaded = true } }
            shell = try adb.open("shell:CLASSPATH=\(micPath) app_process / cn.felix021.scrcpy.MicServer scrcpy_ios_mic_\(id) \(micPath) keep")
            let ready = DispatchSemaphore(value: 0), logLock = NSLock(); var text = ""
            let logStream = shell!
            Thread.detachNewThread {
                do { while true { let value = try logStream.readChunk(); let line = String(decoding: value, as: UTF8.self); logLock.withValue { text = String((text + line).suffix(3000)) }; if line.contains("MIC_READY") { ready.signal() } } } catch { ready.signal() }
            }
            guard ready.wait(timeout: .now() + 15) == .success, logLock.withValue({ text.contains("MIC_READY") }) else { throw ScrcpyError.message("Remote microphone audio routing is unavailable") }
            stream = try openSocket(adb, name: "scrcpy_ios_mic_" + id)
            let committed = lock.withValue { () -> Bool in guard !closing && microphoneEpoch == epoch && profile.forwardMic else { return false }; microphoneShell = shell; microphoneStream = stream; return true }
            if !committed { shell?.close(); stream?.close() }
        } catch {
            shell?.close(); stream?.close()
            microphoneFailed(error, epoch: epoch)
        }
    }
    public func microphonePCM(_ bytes: Data) {
        guard !bytes.isEmpty && bytes.count <= 4096 && bytes.count % 2 == 0 else { return }
        let channel = lock.withValue { () -> AdbStream? in guard !closing && profile.forwardMic && micPending < 4, let channel = microphoneStream else { return nil }; micPending += 1; return channel }
        guard let channel else { return }
        var packet = Data(); packet.appendBE(UInt16(bytes.count)); packet += bytes
        pcmQueue.async { [weak self] in defer { self?.lock.withValue { self?.micPending -= 1 } }; try? channel.write(packet) }
    }
    private func fail(_ error: Error) {
        let shouldReport = lock.withValue { !closing }
        if shouldReport { disconnect(graceful: false); onFailure?(error) }
    }
    public func disconnect(graceful: Bool = true) {
        let owned: (AdbConnection?, RemoteSettings?, [AdbStream], Bool)? = lock.withValue {
            guard !closing else { return nil }; closing = true; audioEpoch += 1; microphoneEpoch += 1
            return (connection, settings, [audioShell, audioStream, microphoneShell, microphoneStream].compactMap { $0 }, panelOff)
        }
        guard let owned else { return }
        owned.2.forEach { $0.close() }
        // Queued key-ups (released as the session ends) go out first; then the phone channel closes.
        let phoneLink = lock.withValue { self.phoneLink }
        let phoneClose = { [self] in
            let (streams, link) = lock.withValue { () -> ([AdbStream], AdbConnection?) in
                defer { phone = nil; phoneShell = nil; self.phoneLink = nil }; return ([phone, phoneShell].compactMap { $0 }, self.phoneLink)
            }
            if graceful { try? streams.first?.flush(timeout: 0.5) }
            streams.forEach { $0.close() }; link?.close()
        }
        if graceful {
            phoneQueue.async(execute: phoneClose)
            // A write stuck waiting for the phone's acknowledgement holds the queue; don't leave the phone server running behind it.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { phoneLink?.close() }
        } else { phoneClose() }
        if !graceful { owned.1?.cancel(); owned.0?.close(); return }
        DispatchQueue.global().async { [self] in
            owned.1?.finish()
            let done = DispatchSemaphore(value: 0)
            controlQueue.async { [weak self] in
                // Light the phone's panel again so it isn't left dark after the session.
                if owned.3 { try? self?.control?.write(Control.wakeDisplay()) }
                try? self?.control?.flush(timeout: 0.5); owned.0?.close(); done.signal()
            }
            if done.wait(timeout: .now() + 2) != .success { owned.0?.close() }
        }
    }
}
