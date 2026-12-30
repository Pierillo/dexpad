import Foundation

#if DEBUG
/// Keep the last display commands locally, so a reported failure can be inspected without restarting the app.
public enum DisplayControlTrace {
    private static let lock = NSLock()
    public static func record(_ event: String) {
        lock.withValue {
            let key = "debug.displayControlTrace", defaults = UserDefaults.standard
            var entries = defaults.stringArray(forKey: key) ?? []
            entries.append(ISO8601DateFormatter().string(from: Date()) + " " + event)
            defaults.set(Array(entries.suffix(32)), forKey: key)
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
    /// Called immediately after reading the 4-byte audio codec header ("raw", "opus", or "aac").
    public var onAudioCodec: ((String) -> Void)?
    /// Called when the Android device copies text to its clipboard (requires clipboard_autosync=true).
    public var onClipboard: ((String) -> Void)?
    /// Called once on connect (with display0Size) and every ~5s while telemetry polling is enabled.
    public var onTelemetry: ((DeviceTelemetry) -> Void)?
    public var onWarning: ((String) -> Void)?
    public var onFailure: ((Error) -> Void)?
    public var onSettingFailed: ((String) -> Void)?

    private let lock = NSLock()
    private var profile: Profile
    private let clientName: String
    private let identity: AdbIdentity
    private let serverURL: URL, microphoneURL: URL
    private var connection: AdbConnection?, control: AdbStream?, settings: RemoteSettings?
    private var videoShell: AdbStream?, audioShell: AdbStream?, audioStream: AdbStream?, audioLink: AdbConnection?
    private var microphoneShell: AdbStream?, microphoneStream: AdbStream?
    private var closing = false, panelOff = false, connected = false, rendered = false, microphoneUploaded = false
    private var dexUhidKeyboard = false, gamepadEnabled = false
    private var audioEpoch = 0, microphoneEpoch = 0, micPending = 0
    private var telemetryEnabled = false, telemetryEpoch = 0
    private var lastStallWake = Date.distantPast

    // Coalescing outgoing queue for the main DeX control channel so Wi-Fi jitter never kills the session.
    private struct ControlItem { let data: Data; let coalesceKey: UInt64? }
    private var controlItems: [ControlItem] = [], controlDraining = false

    // Second, control-only server on the phone's own display (0): mouse and keys cross over to it from DeX.
    private var phone: AdbStream?, phoneShell: AdbStream?, phoneLink: AdbConnection?
    private var phoneStarting = false, lastPhoneAttempt = Date.distantPast
    private enum PhoneItem { case raw(Data), mouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int) }
    private var phoneItems: [PhoneItem] = [], phoneDraining = false
    /// Called when the phone-screen channel goes away mid-session (its server died or a write failed).
    public var onPhoneClosed: (() -> Void)?

    private let phoneQueue = DispatchQueue(label: "scrcpy.phone")
    private var audioQueue = DispatchQueue(label: "scrcpy.audio.settings"), micQueue = DispatchQueue(label: "scrcpy.mic.settings")
    private let controlQueue = DispatchQueue(label: "scrcpy.control"), pcmQueue = DispatchQueue(label: "scrcpy.mic.pcm")
    private let telemetryQueue = DispatchQueue(label: "scrcpy.telemetry")
    private let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    private var serverPath: String { "/data/local/tmp/scrcpy-ios-\(id).jar" }
    private var videoPath: String { "/data/local/tmp/scrcpy-ios-video-\(id).jar" }
    private var micPath: String { "/data/local/tmp/scrcpy-ios-mic-\(id).jar" }
    private var lastLandscape = false

    public init(profile: Profile, identity: AdbIdentity, serverURL: URL, microphoneURL: URL, clientName: String = "scrcpy-ios") throws {
        self.clientName = clientName
        try profile.validate(); var safe = profile; safe.forwardMic = profile.forwardMic && !profile.viewOnly
        // `wm user-rotation` would rotate the phone's own panel, not the DeX display.
        if profile.desktop || profile.inputOnly { safe.syncRotation = false }
        // Keyboard-and-mouse-only sessions run no video or audio server, just the phone-screen input server.
        if profile.inputOnly { safe.forwardAudio = false; safe.forwardMic = false }
        self.profile = safe; self.identity = identity; self.serverURL = serverURL; self.microphoneURL = microphoneURL
        self.telemetryEnabled = safe.showHud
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
                if name == "Video" && (text.lowercased().contains("display") || text.contains("ERROR")) { DisplayControlTrace.record("server: \(text.trimmingCharacters(in: .whitespacesAndNewlines))") }
                #endif
                if text.contains("ERROR") { self?.onWarning?("\(name): \(text.prefix(400))") } } } catch { }
        }
    }

    private func videoServerCommand(profile: Profile, scid: String, lowLatencyOptions: Bool) -> String {
        let sizeArg = profile.desktop ? "max_size=0" : "max_size=\(profile.maxSize)"
        let codecOptions = lowLatencyOptions ? " video_codec_options=low-latency:int=1,priority:int=0,max-bframes:int=0,i-frame-interval:int=5" : ""
        let desktopArgs = profile.desktop ? " new_display=\(profile.desktopSize) flex_display=true vd_desktop_mode=true keep_active=true screen_off_timeout=86400000" : ""
        return "CLASSPATH=\(videoPath) app_process / com.genymobile.scrcpy.Server 5.2 scid=\(scid) tunnel_forward=true audio=false video=true cleanup=true clipboard_autosync=true power_on=true \(sizeArg) video_bit_rate=\(profile.bitrate * 1000000) max_fps=\(profile.fps) video_codec=\(profile.codec)\(codecOptions) control=\(!profile.viewOnly) stay_awake=false\(desktopArgs)"
    }

    private func startVideoHandshake(adb: AdbConnection, profile: Profile, lowLatencyOptions: Bool) throws -> (shell: AdbStream, video: AdbStream, control: AdbStream?, name: String, codec: UInt32, initialSize: (Int, Int)?, initialFrame: VideoFrame?) {
        // The high bit is reserved by scrcpy's scid parser.
        let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
        let command = videoServerCommand(profile: profile, scid: scid, lowLatencyOptions: lowLatencyOptions)
        let shell = try adb.open("shell:" + owned(command))
        lock.withValue { videoShell = shell }
        drain(shell, name: "Video")
        var video: AdbStream?
        var channel: AdbStream?
        do {
            video = try openSocket(adb, name: "scrcpy_" + scid)
            guard try video!.read(1)[0] == 0 else { throw ScrcpyError.message("Invalid video handshake") }
            if !profile.viewOnly {
                channel = try adb.open("localabstract:scrcpy_" + scid)
                lock.withValue { control = channel }
            }
            let name = String(decoding: try video!.read(64), as: UTF8.self).replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let codec = try video!.read(4).uint32BE()
            guard codec == 0x68323634 || codec == 0x68323635 else { throw ScrcpyError.message("Unsupported video codec") }
            // Read the first 12-byte header (scrcpy v5.2 writes session-meta dimensions AFTER MediaCodec.configure/start,
            // so reading it here catches any video_codec_options rejection inside the fallback retry scope).
            let header = try video!.read(12), flags = header.uint64BE(), count = header.uint32BE(8)
            var initialSize: (Int, Int)?
            var initialFrame: VideoFrame?
            if flags & (1 << 63) != 0 {
                let width = Int(header.uint32BE(4)), height = Int(count)
                guard width > 0 && height > 0 && width <= 16384 && height <= 16384 else { throw ScrcpyError.message("Invalid video dimensions") }
                initialSize = (width, height)
            } else {
                guard count > 0 && count <= 16 * 1024 * 1024 else { throw ScrcpyError.message("Invalid video frame") }
                initialFrame = VideoFrame(bytes: try video!.read(Int(count)), pts: flags & ((1 << 61) - 1), config: flags & (1 << 62) != 0, keyframe: flags & (1 << 61) != 0)
            }
            return (shell, video!, channel, name, codec, initialSize, initialFrame)
        } catch {
            lock.withValue {
                if videoShell === shell { videoShell = nil }
                if let channel, control === channel { control = nil }
            }
            try? shell.write(Data("q\n".utf8))
            shell.close(); video?.close(); channel?.close()
            throw error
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

        // 1-shot telemetry query on connect to report display0Size + initial battery/temp.
        telemetryQueue.async { [weak self] in
            guard let self, self.active, let telemetry = RemoteSettings.queryTelemetry(connection: adb, includeDisplaySize: true) else { return }
            self.onTelemetry?(telemetry)
        }

        let server = try Data(contentsOf: serverURL)
        try push(adb, path: serverPath, data: server)
        // scrcpy cleanup unlinks its own JAR. Keep audio's copy available for later toggles.
        try push(adb, path: videoPath, data: server)
        guard active else { return }
        if profile.inputOnly {
            guard !profile.viewOnly else { throw ScrcpyError.message("Keyboard and mouse only needs control; turn off View only") }
            startPhone(); return  // ready once the phone-input server answers
        }

        let wantsLowLatency = profile.codec == "h265"
        let started: (shell: AdbStream, video: AdbStream, control: AdbStream?, name: String, codec: UInt32, initialSize: (Int, Int)?, initialFrame: VideoFrame?)
        do {
            started = try startVideoHandshake(adb: adb, profile: profile, lowLatencyOptions: wantsLowLatency)
        } catch {
            // 1-time fallback without vendor low-latency video_codec_options so connection never breaks.
            guard wantsLowLatency, active else { throw error }
            try push(adb, path: videoPath, data: server)
            started = try startVideoHandshake(adb: adb, profile: profile, lowLatencyOptions: false)
        }

        if let channel = started.control {
            if profile.desktop {
                // Initial panel-off + 90s MDM keepalive (beats 5-min Work Profile lock without 4s in-hand blackout).
                setDisplayPower(false)
                watchMdmKeepalive()
                startPhone()
            }
            Thread.detachNewThread { [weak self] in
                do {
                    while self?.active == true {
                        let message = try DeviceMessage.read(from: channel)
                        if case .clipboard(let text) = message {
                            self?.onClipboard?(text)
                        }
                    }
                } catch {
                    if self?.active == true { self?.fail(error) }
                }
            }
        }

        let (audioEp, micEp, startTelemetry) = lock.withValue { () -> (Int, Int, Int?) in
            connected = true
            let telEpoch: Int? = telemetryEnabled ? { telemetryEpoch += 1; return telemetryEpoch }() : nil
            return (audioEpoch, microphoneEpoch, telEpoch)
        }
        audioQueue.async { [weak self] in self?.updateAudio(epoch: audioEp) }
        micQueue.async { [weak self] in self?.updateMicrophone(epoch: micEp) }
        if let startTelemetry { scheduleTelemetry(epoch: startTelemetry) }

        onStatus?("Receiving \(started.name)")
        if let (width, height) = started.initialSize {
            onSize?(width, height)
        }
        if let frame = started.initialFrame {
            onVideo?(frame)
            if !frame.config && lock.withValue({ !rendered }) {
                lock.withValue { rendered = true }; onReady?(started.name)
            }
        }
        let video = started.video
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
                lock.withValue { rendered = true }; onReady?(started.name)
            }
        }
    }

    // MARK: - Phone-screen (display 0) input link

    public func ensurePhone() {
        let shouldStart = lock.withValue { () -> Bool in
            guard !closing, !profile.viewOnly, phone == nil, !phoneStarting else { return false }
            guard Date().timeIntervalSince(lastPhoneAttempt) >= 2.0 else { return false }
            phoneStarting = true
            lastPhoneAttempt = Date()
            return true
        }
        if shouldStart { launchPhoneThread() }
    }

    private func startPhone() {
        let shouldStart = lock.withValue { () -> Bool in
            guard !closing, phone == nil, !phoneStarting else { return false }
            phoneStarting = true
            lastPhoneAttempt = Date()
            return true
        }
        if shouldStart { launchPhoneThread() }
    }

    private func launchPhoneThread() {
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            var shell: AdbStream?, stream: AdbStream?, started = false
            defer { self.lock.withValue { self.phoneStarting = false } }
            do {
                // Its own TCP connection: each write waits for the phone's acknowledgement, and on the shared
                // connection those queue behind video frames, which made the cursor lag.
                let profile = self.lock.withValue { self.profile }
                let adb = try AdbConnection(host: profile.host, port: profile.port, identity: self.identity, clientName: self.clientName, proxy: profile.proxy)
                adb.onClose = { [weak self] _ in self?.dropPhone() }
                guard self.lock.withValue({ () -> Bool in guard !self.closing else { return false }; self.phoneLink = adb; return true }) else { adb.close(); return }
                try adb.connect()
                // serverPath, not videoPath: the DeX server's cleanup=true deletes its own JAR.
                let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
                shell = try adb.open("shell:" + self.owned("CLASSPATH=\(self.serverPath) app_process / com.genymobile.scrcpy.Server 5.2 scid=\(scid) tunnel_forward=true video=false audio=false control=true cleanup=false power_on=false clipboard_autosync=false send_device_meta=false"))
                self.drain(shell!, name: "Phone")
                stream = try self.openSocket(adb, name: "scrcpy_" + scid)
                guard try stream!.read(1)[0] == 0 else { throw ScrcpyError.message("Invalid phone handshake") }
                try stream!.write(Control.uhidMouseCreate())
                let kept = self.lock.withValue { () -> Bool in
                    guard !self.closing else { return false }
                    self.phone = stream; self.phoneShell = shell; self.phoneStarting = false; return true
                }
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
            defer { phone = nil; phoneShell = nil; phoneLink = nil; phoneStarting = false }
            return ([phone, phoneShell].compactMap { $0 }, phoneLink)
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
                guard phoneItems.count < 512 else { return false }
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

    // MARK: - Helpers

    private func openSocket(_ adb: AdbConnection, name: String) throws -> AdbStream {
        for _ in 0..<100 {
            guard active else { throw ScrcpyError.message("Cancelled") }
            if let stream = try? adb.open("localabstract:" + name, timeout: 1) { return stream }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw ScrcpyError.message("Remote service did not create its socket")
    }

    private func push(_ adb: AdbConnection, path: String, data: Data) throws {
        try adb.pushFile(remotePath: path, data: data, mode: 33216, shouldContinue: { [weak self] in self?.active == true })
    }

    /// Push a user file into `/sdcard/Download/<sanitized>` and trigger Android's media scanner.
    public func pushFileToDownloads(filename: String, data: Data) throws -> String {
        guard let adb = lock.withValue({ !closing ? connection : nil }) else {
            throw ScrcpyError.message("Session is not connected")
        }
        let safeName = Self.sanitizeFilename(filename)
        let remotePath = "/sdcard/Download/\(safeName)"
        try adb.pushFile(remotePath: remotePath, data: data, mode: 0o100644, shouldContinue: { [weak self] in self?.active == true })
        let escaped = remotePath.replacingOccurrences(of: "'", with: "'\\''")
        _ = try? adb.shell("am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file://\(escaped)' >/dev/null 2>&1", timeout: 4)
        return remotePath
    }

    static func sanitizeFilename(_ name: String) -> String {
        let base = URL(fileURLWithPath: name).lastPathComponent
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- ()")
        var cleaned = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { cleaned = "file" }
        if cleaned.utf8.count > 120 { cleaned = String(cleaned.prefix(120)) }
        return cleaned
    }

    // MARK: - Main DeX control channel (with move coalescing)

    /// Identify coalescible continuous events (touch/mouse/stylus ACTION_MOVE=2, ACTION_HOVER_MOVE=7, gamepad UHID=4).
    private static func coalesceKey(for bytes: Data) -> UInt64? {
        if bytes.count == 32 && bytes[0] == 2 && (bytes[1] == 2 || bytes[1] == 7) {
            let pointer = bytes.uint64BE(2)
            return (UInt64(bytes[1]) << 56) ^ (pointer & 0x00ff_ffff_ffff_ffff)
        }
        if bytes.count >= 5 && bytes[0] == 13 && bytes.uint16BE(1) == 4 {
            return 0x4741_4d45_5041_4404 // gamepad report
        }
        return nil
    }

    public func send(_ bytes: Data) {
        let key = Self.coalesceKey(for: bytes)
        let start = lock.withValue { () -> Bool in
            guard !closing, !profile.viewOnly, control != nil else { return false }
            if let key {
                if let last = controlItems.last, last.coalesceKey == key {
                    controlItems[controlItems.count - 1] = ControlItem(data: bytes, coalesceKey: key)
                } else if controlItems.count > 4 {
                    // Under Wi-Fi congestion, replace any queued move with the same key or drop stale moves rather than failing.
                    if let idx = controlItems.lastIndex(where: { $0.coalesceKey == key }) {
                        controlItems[idx] = ControlItem(data: bytes, coalesceKey: key)
                    } else if controlItems.count < 128 {
                        controlItems.append(ControlItem(data: bytes, coalesceKey: key))
                    }
                } else {
                    controlItems.append(ControlItem(data: bytes, coalesceKey: key))
                }
            } else {
                if controlItems.count >= 512 {
                    controlItems.removeAll { $0.coalesceKey != nil }
                }
                guard controlItems.count < 512 else { return false }
                controlItems.append(ControlItem(data: bytes, coalesceKey: nil))
            }
            guard !controlDraining else { return false }
            controlDraining = true
            return true
        }
        if start { controlQueue.async { [weak self] in self?.drainControl() } }
    }

    public func sendMouseMove(_ bytes: Data) { send(bytes) }

    private func drainControl() {
        while let (stream, item) = lock.withValue({ () -> (AdbStream, ControlItem)? in
            guard !closing, let control, !controlItems.isEmpty else {
                controlDraining = false; controlItems.removeAll(); return nil
            }
            return (control, controlItems.removeFirst())
        }) {
            do { try stream.write(item.data) } catch { fail(error); return }
        }
    }

    public func key(_ code: UInt32, meta: UInt32 = 0) { send(Control.chord(code, meta: meta)) }
    public func paste(_ text: String) throws { send(try Control.paste(text)) }
    public func setClipboard(_ text: String, paste: Bool = false) throws { send(try Control.setClipboard(text, paste: paste)) }
    public func expandNotifications() { send(Data([5])) }
    public func expandSettings() { send(Data([6])) }

    /// Attach or detach a virtual UHID boot keyboard (id 3) on the main DeX control channel.
    public func setDeXUhidKeyboard(_ enabled: Bool) {
        let changed = lock.withValue { () -> Bool in
            guard dexUhidKeyboard != enabled else { return false }
            dexUhidKeyboard = enabled; return true
        }
        guard changed else { return }
        send(enabled ? Control.uhidKeyboardCreate(id: 3) : Control.uhidDestroy(id: 3))
    }

    /// Send an 8-byte boot HID keyboard report over the main DeX UHID keyboard (id 3).
    public func sendUhidKeyboard(modifiers: UInt8, keys: [UInt8]) {
        send(Control.uhidKeyboardInput(id: 3, modifiers: modifiers, keys: keys))
    }

    /// Attach or detach a virtual UHID gamepad (id 4) on the main DeX control channel.
    public func setGamepad(_ enabled: Bool) {
        let changed = lock.withValue { () -> Bool in
            guard gamepadEnabled != enabled else { return false }
            gamepadEnabled = enabled; return true
        }
        guard changed else { return }
        send(enabled ? Control.uhidGamepadCreate(id: 4) : Control.uhidDestroy(id: 4))
    }

    /// Send a raw HID gamepad report over the main DeX UHID gamepad (id 4).
    public func sendGamepad(report: Data) {
        send(Control.uhidGamepadInput(id: 4, report: report))
    }

    // MARK: - Power, MDM keepalive & stall recovery

    /// Low-frequency (90s) keepalive to prevent Work Profile MDM (`maximumTimeToUnlock=300000`) from locking
    /// display 0 while DeX is active — without hammering `displayPower(false)` every 4s or blanking the phone in hand.
    private func watchMdmKeepalive() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self, self.active else { return }
            let isPanelOff = self.lock.withValue { self.panelOff }
            // Poke user activity to reset MDM idle timer; only re-blank if the user still wants the panel off.
            self.send(isPanelOff ? (Control.chord(224) + Control.displayPower(false)) : Control.chord(224))
            self.watchMdmKeepalive()
        }
    }

    /// Called by the video pipeline/app when decoded frames stall (>2–3s) while DeX is active (e.g. accidental side-button sleep).
    public func notifyVideoStall() {
        let shouldWake = lock.withValue { () -> Bool in
            guard !closing, profile.desktop, !profile.viewOnly, control != nil else { return false }
            guard Date().timeIntervalSince(lastStallWake) >= 5.0 else { return false }
            lastStallWake = Date()
            return true
        }
        guard shouldWake else { return }
        let isPanelOff = lock.withValue { panelOff }
        send(isPanelOff ? (Control.chord(224) + Control.displayPower(false)) : Control.chord(224))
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

    // MARK: - Remote settings & Telemetry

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

    public func setTelemetryEnabled(_ enabled: Bool) {
        let startEpoch = lock.withValue { () -> Int? in
            guard telemetryEnabled != enabled else { return nil }
            telemetryEnabled = enabled
            telemetryEpoch += 1
            return (enabled && connected && !closing) ? telemetryEpoch : nil
        }
        if let startEpoch { scheduleTelemetry(epoch: startEpoch) }
    }

    private func scheduleTelemetry(epoch: Int) {
        telemetryQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            guard let adb = self.lock.withValue({ (!self.closing && self.telemetryEnabled && self.telemetryEpoch == epoch) ? self.connection : nil }) else { return }
            if let telemetry = RemoteSettings.queryTelemetry(connection: adb, includeDisplaySize: false) {
                self.onTelemetry?(telemetry)
            }
            if self.lock.withValue({ !self.closing && self.telemetryEnabled && self.telemetryEpoch == epoch }) {
                self.scheduleTelemetry(epoch: epoch)
            }
        }
    }

    // MARK: - Audio (dedicated ADB connection + raw/opus/aac negotiation)

    public func setAudio(_ value: Bool) {
        let epoch = lock.withValue { () -> Int in profile.forwardAudio = value && !profile.inputOnly; audioEpoch += 1; return audioEpoch }
        audioQueue.async { [weak self] in self?.updateAudio(epoch: epoch) }
    }

    private func updateAudio(epoch: Int) {
        guard lock.withValue({ !closing && connected && audioEpoch == epoch }) else { return }
        let old = lock.withValue { () -> (AdbStream?, AdbStream?, AdbConnection?) in
            let tuple = (audioShell, audioStream, audioLink)
            audioShell = nil; audioStream = nil; audioLink = nil
            return tuple
        }
        try? old.0?.write(Data("q\n".utf8)); old.0?.close(); old.1?.close(); old.2?.close()
        guard let (mainAdb, profile) = lock.withValue({ () -> (AdbConnection, Profile)? in
            guard !closing && connected && profile.forwardAudio && audioEpoch == epoch, let connection else { return nil }
            return (connection, profile)
        }) else { return }

        // Prefer a dedicated ADB connection so video keyframes never HoL-block audio; fallback to main connection.
        var dedicated: AdbConnection?
        if let link = try? AdbConnection(host: profile.host, port: profile.port, identity: identity, clientName: clientName, proxy: profile.proxy) {
            if (try? link.connect()) != nil { dedicated = link } else { link.close() }
        }
        let adb = dedicated ?? mainAdb

        let candidates = profile.proxy.enabled ? ["opus", "aac"] : ["raw", "aac"]
        var lastError: Error = ScrcpyError.message("Remote audio unavailable")

        for codec in candidates {
            guard lock.withValue({ !closing && audioEpoch == epoch && profile.forwardAudio }) else {
                dedicated?.close(); return
            }
            var shell: AdbStream?, stream: AdbStream?
            do {
                let scid = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
                let bitrateArg = codec == "opus" ? " audio_bit_rate=192000" : ""
                shell = try adb.open("shell:" + owned("CLASSPATH=\(serverPath) app_process / com.genymobile.scrcpy.Server 5.2 scid=\(scid) tunnel_forward=true video=false audio=true audio_codec=\(codec)\(bitrateArg) control=false cleanup=false send_device_meta=false"))
                drain(shell!, name: "Audio")
                stream = try openSocket(adb, name: "scrcpy_" + scid)
                guard try stream!.read(1)[0] == 0 else { throw ScrcpyError.message("Invalid audio handshake") }
                let fourCC = try stream!.read(4).uint32BE()
                let resolvedCodec: String
                switch fourCC {
                case 0x00726177: resolvedCodec = "raw"
                case 0x6f707573: resolvedCodec = "opus"
                case 0x00616163: resolvedCodec = "aac"
                default: throw ScrcpyError.message("Remote audio requires Android 11+ and an unlocked device")
                }
                let committed = lock.withValue { () -> Bool in
                    guard !closing && audioEpoch == epoch && profile.forwardAudio else { return false }
                    audioShell = shell; audioStream = stream; audioLink = dedicated; return true
                }
                guard committed else { shell?.close(); stream?.close(); dedicated?.close(); return }
                onAudioCodec?(resolvedCodec)
                let input = stream!
                Thread.detachNewThread { [weak self] in
                    do {
                        while self?.audioCurrent(epoch) == true {
                            let header = try input.read(12), length = header.uint32BE(8)
                            guard length > 0 && length <= 1024 * 1024 else { throw ScrcpyError.message("Invalid audio frame") }
                            let bytes = try input.read(Int(length))
                            if self?.audioCurrent(epoch) == true {
                                self?.onAudio?(bytes, header.uint64BE() & (1 << 62) != 0)
                            }
                        }
                    } catch { self?.audioFailed(error, epoch: epoch) }
                    input.close()
                }
                return
            } catch {
                try? shell?.write(Data("q\n".utf8))
                shell?.close(); stream?.close()
                lastError = error
            }
        }
        dedicated?.close()
        audioFailed(lastError, epoch: epoch)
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

    // MARK: - Shutdown

    private func fail(_ error: Error) {
        let shouldReport = lock.withValue { !closing }
        if shouldReport { disconnect(graceful: false); onFailure?(error) }
    }

    public func disconnect(graceful: Bool = true) {
        let owned: (AdbConnection?, AdbConnection?, RemoteSettings?, [AdbStream], Bool, Bool, Bool)? = lock.withValue {
            guard !closing else { return nil }
            closing = true; audioEpoch += 1; microphoneEpoch += 1; telemetryEpoch += 1
            let streams = [audioShell, audioStream, microphoneShell, microphoneStream].compactMap { $0 }
            let result = (connection, audioLink, settings, streams, panelOff, dexUhidKeyboard, gamepadEnabled)
            audioShell = nil; audioStream = nil; audioLink = nil; microphoneShell = nil; microphoneStream = nil
            dexUhidKeyboard = false; gamepadEnabled = false
            return result
        }
        guard let owned else { return }
        owned.3.forEach { $0.close() }
        owned.1?.close()

        // Queued key-ups (released as the session ends) go out first; then the phone channel closes.
        let phoneLink = lock.withValue { self.phoneLink }
        let phoneClose = { [self] in
            let (streams, link) = lock.withValue { () -> ([AdbStream], AdbConnection?) in
                defer { phone = nil; phoneShell = nil; self.phoneLink = nil; phoneStarting = false }
                return ([phone, phoneShell].compactMap { $0 }, self.phoneLink)
            }
            if graceful { try? streams.first?.flush(timeout: 0.5) }
            streams.forEach { $0.close() }; link?.close()
        }
        if graceful {
            phoneQueue.async(execute: phoneClose)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { phoneLink?.close() }
        } else { phoneClose() }

        if !graceful { owned.2?.cancel(); owned.0?.close(); return }
        DispatchQueue.global().async { [self] in
            owned.2?.finish()
            let done = DispatchSemaphore(value: 0)
            controlQueue.async { [weak self] in
                if owned.5 { try? self?.control?.write(Control.uhidDestroy(id: 3)) }
                if owned.6 { try? self?.control?.write(Control.uhidDestroy(id: 4)) }
                // Light the phone's panel again so it isn't left dark after the session.
                if owned.4 { try? self?.control?.write(Control.wakeDisplay()) }
                try? self?.control?.flush(timeout: 0.5); owned.0?.close(); done.signal()
            }
            if done.wait(timeout: .now() + 2) != .success { owned.0?.close() }
        }
    }
}
