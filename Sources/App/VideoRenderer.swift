import Foundation
import UIKit
import CoreImage
import AVFoundation
import VideoToolbox
import ScrcpyCore

final class VideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    let overview = AVSampleBufferDisplayLayer()
    private let frameLock = NSLock()
    private var overviewVisible = false
    private var latest: CMSampleBuffer?
    private var latestPixelBuffer: CVPixelBuffer?
    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])

    var onFirstFrame: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Called approximately once per second with `(fps, mbps)`.
    var onStats: ((Double, Double) -> Void)?

    private let queue = DispatchQueue(label: "scrcpy.video.decode", qos: .userInteractive)
    private let queueLimit = DispatchSemaphore(value: 2)
    private let stateLock = NSLock()
    private var stopped = false
    private var vtInFlight = 0
    private var decoder: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sets: [Int: Data] = [:]
    private let hevc: Bool
    private var decoded = false
    private var awaitingKeyframe = false
    private var consecutiveKeyframeFailures = 0

    // Live throughput stats (guarded by statsLock)
    private let statsLock = NSLock()
    private var statsWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var statsFrames = 0
    private var statsBytes = 0

    init(codec: String) {
        hevc = codec == "h265"
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.contentsScale = UIScreen.main.nativeScale
        overview.videoGravity = .resizeAspect
    }

    func setOverviewVisible(_ visible: Bool) {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard overviewVisible != visible else { return }
        overviewVisible = visible
        if visible, let latest { overview.enqueue(latest) }
        if !visible { overview.flushAndRemoveImage() }
    }

    /// Captures the most recently decoded frame as a `UIImage` for instant screenshots.
    func captureCurrentFrame() -> UIImage? {
        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        frameLock.unlock()
        guard let pixelBuffer else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    func consume(_ frame: VideoFrame) {
        stateLock.lock()
        let isStopped = stopped
        stateLock.unlock()
        guard !isStopped else { return }

        if !frame.config {
            statsLock.lock()
            statsBytes += frame.bytes.count
            statsLock.unlock()
        }

        // Bound queued async decode work without blocking on per-frame VT waits.
        queueLimit.wait()
        queue.async { [self] in
            defer { queueLimit.signal() }
            stateLock.lock()
            let cancelled = stopped
            stateLock.unlock()
            guard !cancelled else { return }
            decode(frame)
        }
    }

    private func decode(_ frame: VideoFrame) {
        // Single-pass scan for Annex-B NAL unit byte ranges without copying the frame into [UInt8].
        var ranges: [(offset: Int, length: Int, type: Int)] = []
        var totalLength = 0
        var hasIDR = false
        var changed = false

        frame.bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var starts: [(prefix: Int, payload: Int)] = []
            var i = 0
            while i + 2 < count {
                if base[i] == 0 && base[i + 1] == 0 {
                    if base[i + 2] == 1 {
                        starts.append((i, i + 3))
                        i += 3
                        continue
                    }
                    if i + 3 < count && base[i + 2] == 0 && base[i + 3] == 1 {
                        starts.append((i, i + 4))
                        i += 4
                        continue
                    }
                }
                i += 1
            }

            ranges.reserveCapacity(starts.count)
            for idx in 0..<starts.count {
                let start = starts[idx].payload
                let end = idx + 1 < starts.count ? starts[idx + 1].prefix : count
                let len = end - start
                guard len > 0 else { continue }
                let firstByte = base[start]
                let type = hevc ? Int((firstByte >> 1) & 63) : Int(firstByte & 31)
                if hevc ? (type == 32 || type == 33 || type == 34) : (type == 7 || type == 8) {
                    let slice = Data(bytes: base + start, count: len)
                    if sets[type] != slice {
                        sets[type] = slice
                        changed = true
                    }
                }
                if hevc ? (type == 19 || type == 20 || type == 21) : (type == 5) {
                    hasIDR = true
                }
                ranges.append((start, len, type))
                totalLength += 4 + len
            }
        }

        guard !ranges.isEmpty else { return }
        if changed {
            do {
                try configure()
            } catch {
                recordKeyframeFailure(error.localizedDescription)
                return
            }
        }
        if frame.config { return }

        let isKeyframe = frame.keyframe || hasIDR
        if awaitingKeyframe {
            guard isKeyframe else { return }
            if decoder == nil {
                do {
                    try configure()
                } catch {
                    recordKeyframeFailure(error.localizedDescription)
                    return
                }
            }
            awaitingKeyframe = false
        }

        guard let decoder, let format else { return }

        // If asynchronous frames somehow back up inside VideoToolbox, briefly drain.
        stateLock.lock()
        let pending = vtInFlight
        stateLock.unlock()
        if pending >= 4 {
            VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        }

        var block: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: 0,
            blockBufferOut: &block
        )
        guard createStatus == noErr, let block else {
            handleDecodeError(createStatus, wasKeyframe: isKeyframe)
            return
        }
        let assureStatus = CMBlockBufferAssureBlockMemory(block)
        guard assureStatus == noErr else {
            handleDecodeError(assureStatus, wasKeyframe: isKeyframe)
            return
        }

        var destPtr: UnsafeMutablePointer<CChar>?
        let ptrStatus = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destPtr)
        guard ptrStatus == noErr, let destRaw = destPtr else {
            handleDecodeError(ptrStatus, wasKeyframe: isKeyframe)
            return
        }

        // Single-pass copy directly into CMBlockBuffer with 4-byte big-endian NAL lengths.
        frame.bytes.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress else { return }
            let dst = UnsafeMutableRawPointer(destRaw).assumingMemoryBound(to: UInt8.self)
            var cursor = 0
            for nal in ranges {
                var beLen = UInt32(nal.length).bigEndian
                memcpy(dst + cursor, &beLen, 4)
                cursor += 4
                memcpy(dst + cursor, srcBase + nal.offset, nal.length)
                cursor += nal.length
            }
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(frame.pts), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = totalLength
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard sampleStatus == noErr, let sample else {
            handleDecodeError(sampleStatus, wasKeyframe: isKeyframe)
            return
        }

        stateLock.lock()
        vtInFlight += 1
        stateLock.unlock()

        var info = VTDecodeInfoFlags()
        let frameFlagRef = UnsafeMutableRawPointer(bitPattern: isKeyframe ? 1 : 0)
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            decoder,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: frameFlagRef,
            infoFlagsOut: &info
        )
        if decodeStatus != noErr {
            stateLock.lock()
            vtInFlight = max(0, vtInFlight - 1)
            stateLock.unlock()
            handleDecodeError(decodeStatus, wasKeyframe: isKeyframe)
        }
    }

    private func configure() throws {
        let types = hevc ? [32, 33, 34] : [7, 8]
        guard types.allSatisfy({ sets[$0] != nil }) else { return }
        invalidateDecoder()

        let buffers = types.map { sets[$0]! as NSData }
        let pointers = buffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = buffers.map { $0.length }
        var description: CMFormatDescription?
        let status = withExtendedLifetime(buffers) {
            pointers.withUnsafeBufferPointer { p in
                sizes.withUnsafeBufferPointer { s -> OSStatus in
                    if hevc {
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: types.count,
                            parameterSetPointers: p.baseAddress!,
                            parameterSetSizes: s.baseAddress!,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &description
                        )
                    }
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: types.count,
                        parameterSetPointers: p.baseAddress!,
                        parameterSetSizes: s.baseAddress!,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        try check(status)
        guard let description else { throw ScrcpyError.message("Video format unavailable") }
        format = description

        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { context, sourceFrameRefCon, status, _, image, pts, _ in
                guard let context else { return }
                let renderer = Unmanaged<VideoRenderer>.fromOpaque(context).takeUnretainedValue()
                renderer.stateLock.lock()
                renderer.vtInFlight = max(0, renderer.vtInFlight - 1)
                let isStopped = renderer.stopped
                renderer.stateLock.unlock()
                guard !isStopped else { return }

                let wasKeyframe = sourceFrameRefCon != nil
                if status == noErr, let image {
                    renderer.present(image, pts: pts)
                } else if status != noErr {
                    renderer.queue.async { [weak renderer] in
                        renderer?.handleDecodeError(status, wasKeyframe: wasKeyframe)
                    }
                }
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        // Omit explicit VideoRange pixel format so VideoToolbox honors HEVC/H.264 VUI full/video range automatically.
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var session: VTDecompressionSession?
        try check(
            VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: description,
                decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: &callback,
                decompressionSessionOut: &session
            )
        )
        if let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        decoder = session
    }

    private func invalidateDecoder() {
        if let decoder {
            VTDecompressionSessionWaitForAsynchronousFrames(decoder)
            VTDecompressionSessionInvalidate(decoder)
            self.decoder = nil
        }
        stateLock.lock()
        vtInFlight = 0
        stateLock.unlock()
    }

    private func handleDecodeError(_ status: OSStatus, wasKeyframe: Bool) {
        stateLock.lock()
        let isStopped = stopped
        stateLock.unlock()
        guard !isStopped else { return }

        // Transient decode error recovery: reset session and wait for next keyframe.
        invalidateDecoder()
        awaitingKeyframe = true
        layer.flush()

        if wasKeyframe {
            recordKeyframeFailure("Video decode error: \(status)")
        }
    }

    private func recordKeyframeFailure(_ message: String) {
        stateLock.lock()
        consecutiveKeyframeFailures += 1
        let exceeded = consecutiveKeyframeFailures >= 5
        if exceeded { stopped = true }
        stateLock.unlock()
        if exceeded {
            onError?(message)
        }
    }

    private func present(_ image: CVPixelBuffer, pts: CMTime) {
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)

        frameLock.lock()
        latest = sample
        latestPixelBuffer = image
        if overviewVisible {
            if overview.status == .failed { overview.flush() }
            overview.enqueue(sample)
        }
        frameLock.unlock()

        stateLock.lock()
        consecutiveKeyframeFailures = 0
        let shouldFireFirstFrame = !decoded
        if shouldFireFirstFrame { decoded = true }
        stateLock.unlock()
        if shouldFireFirstFrame {
            onFirstFrame?()
        }

        // Update live FPS / Mbps telemetry ~1/sec.
        let now = CFAbsoluteTimeGetCurrent()
        var emitStats: (Double, Double)?
        statsLock.lock()
        statsFrames += 1
        let elapsed = now - statsWindowStart
        if elapsed >= 1.0 {
            let fps = Double(statsFrames) / elapsed
            let mbps = (Double(statsBytes) * 8.0) / (elapsed * 1_000_000.0)
            statsFrames = 0
            statsBytes = 0
            statsWindowStart = now
            emitStats = (fps, mbps)
        }
        statsLock.unlock()
        if let (fps, mbps) = emitStats {
            onStats?(fps, mbps)
        }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw ScrcpyError.message("VideoToolbox error: \(status)") }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        queue.async { [self] in
            invalidateDecoder()
            layer.flushAndRemoveImage()
            frameLock.lock()
            overviewVisible = false
            latest = nil
            latestPixelBuffer = nil
            overview.flushAndRemoveImage()
            frameLock.unlock()
        }
    }
}
