import SwiftUI
import AVFoundation
import AVKit
import QuartzCore
@preconcurrency import ScrcpyCore
import Network

func L(_ chinese: String, _ english: String) -> String {
    let preference = UserDefaults.standard.string(forKey: "language") ?? "system"
    return (preference == "zh" || preference == "system" && Locale.preferredLanguages.first?.hasPrefix("zh") == true) ? chinese : english
}

private func userMessage(_ error: Error) -> String {
    guard let proxy = error as? ProxyFailure else { return error.localizedDescription }
    switch proxy {
    case .transport: return L("无法连接代理服务器","Could not connect to the proxy server")
    case .tls: return L("无法建立安全代理连接，请检查地址和证书","Secure proxy connection failed; check the address and certificate")
    case .settings: return L("请输入有效的代理地址、类型和端口","Enter a valid proxy type, host and port")
    case .credentials: return L("代理凭据无效：用户名不能含冒号，每项最多 255 字节","Invalid proxy credentials: no colon in username, at most 255 bytes each")
    case .authentication: return L("代理认证失败，请检查用户名和密码","Proxy authentication failed; check username and password")
    case .connection: return L("代理无法连接目标设备","Proxy could not connect to the target device")
    case .response, .headerTooLarge: return L("代理响应无效","Invalid proxy response")
    case .target: return L("代理不支持此目标地址","The proxy cannot use this target address")
    }
}

private final class DisplayLinkProxy: NSObject {
    @objc func tick() {}
}

private struct SavedProfiles: Codable { var last = Profile.dex; var profiles: [Profile] = [] }
extension Profile { /// New profiles in the app start in DeX desktop mode; core keeps mirroring as its default.
    static var dex: Profile { var value = Profile(); value.desktop = true; return value } }
private final class ProfileStore {
    let directory: URL
    var file: URL { directory.appendingPathComponent("profiles.json") }
    init() throws {
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Scrcpy", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues(); resource.isExcludedFromBackup = true; var url = directory; try url.setResourceValues(resource)
    }
    func load() throws -> SavedProfiles { if !FileManager.default.fileExists(atPath: file.path) { return SavedProfiles() }; return try JSONDecoder().decode(SavedProfiles.self, from: Data(contentsOf: file)) }
    func save(_ value: SavedProfiles) throws { try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
}

@MainActor final class AppModel: NSObject, ObservableObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    @Published var profile = Profile.dex
    @Published var host = ""
    @Published var port = "5555"
    @Published var proxyPort = "1080"
    @Published var size = "1600"
    @Published var bitrate = "6"
    @Published var fps = "60"
    @Published var desktopDpi = "380"
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "system" { didSet { UserDefaults.standard.set(language, forKey: "language") } }
    @Published var localName = UserDefaults.standard.string(forKey:"localName") ?? UIDevice.current.name { didSet { UserDefaults.standard.set(localName,forKey:"localName") } }
    @Published var profiles: [Profile] = []
    @Published var active = false
    @Published var ready = false
    @Published var keyboardVisible = false
    @Published var status = ""
    @Published var notice: String?
    @Published var videoWidth = 1080
    @Published var videoHeight = 2340
    @Published var renderer = VideoRenderer(codec: "h264")
    @Published var deviceName = ""
    @Published var pipActive = false
    @Published var zoomPercent = 100
    @Published var remoteScreenOff = false
    @Published var discoveredDevices: [AdbService] = []
    @Published var hotspotGateway: String? = nil
    @Published var reconnecting = false
    @Published var reconnectAttempt = 0
    @Published var liveFps: Double = 0
    @Published var liveMbps: Double = 0
    @Published var liveBattery: Int? = nil
    @Published var liveTempC: Double? = nil
    @Published var display0Size: CGSize = CGSize(width: 1440, height: 3120)

    var mapCmdToCtrl: Bool { profile.mapCmdToCtrl }
    var naturalScroll: Bool { profile.naturalScroll }
    var scrollSpeed: Double { profile.scrollSpeed }
    var advertisedLocalName: String { (try? AdbIdentity.deviceLabel(localName)) ?? L("名称需为 1–120 字节","Name must contain 1–120 UTF-8 bytes") }
    var effectiveLocale: Locale { language == "system" ? .current : Locale(identifier: language == "zh" ? "zh-Hans" : "en") }

    private var store: ProfileStore?, session: ScrcpySession?, audio: AudioBridge?
    private var generation = UUID()
    private var landscape = UIScreen.main.bounds.width > UIScreen.main.bounds.height
    private var pipController: AVPictureInPictureController?
    private var pipStarting = false
    private var reconnectOnForeground = false
    private var userSetRemoteScreen = false
    private var wasReadyBeforeDrop = false
    private var reconnectWork: DispatchWorkItem?
    private var backgroundGraceWork: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var proMotionLink: CADisplayLink?
    private let discovery = AdbDiscovery()
    private let usbMonitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var usbScanning = false
    private var lastSyncedClipboard: String?
    private var lastPasteboardChangeCount = -1
    private let frameTimeLock = NSLock()
    private var lastVideoFrameTime: CFAbsoluteTime = 0
    private var lastStallNotifyTime: CFAbsoluteTime = 0

    var cancelInput: (() -> Void)?
    var togglePhoneInput: (() -> Void)?, autoEnterPhone: (() -> Void)?
    var resetModifiers: (() -> Void)?
    var zoomCommand: ((ZoomCommand) -> Void)?

    override init() {
        super.init()
        do { let store = try ProfileStore(); self.store = store
            #if DEBUG
            if CommandLine.arguments.contains("--ui-test-reset") {
                try? FileManager.default.removeItem(at:store.file)
                for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("controls.tray.") || key.hasPrefix("controls.map.") {
                    UserDefaults.standard.removeObject(forKey:key)
                }
            }
            #endif
            let saved = try store.load(); profiles = saved.profiles; apply(saved.last)
        } catch { notice = L("无法读取已保存配置：", "Cannot read saved profiles: ") + userMessage(error) }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let testHost = env["SCRCPY_TEST_HOST"] { host = testHost; port = env["SCRCPY_TEST_PORT"] ?? "5555"; profile.forwardAudio = env["SCRCPY_TEST_AUDIO"] == "1"; profile.syncRotation = false; if let codec = env["SCRCPY_TEST_CODEC"] { profile.codec = codec } }
        if CommandLine.arguments.contains("--ui-test-mirror") {
            active = true; ready = true; status = "Preview"; profile.forwardAudio = false
            profile.viewOnly = CommandLine.arguments.contains("--ui-test-view-only")
        }
        if CommandLine.arguments.contains("--autoconnect") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.connect() } }
        #endif

        hotspotGateway = LocalAddress.defaultGatewayIPv4()
        discovery.onChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discoveredDevices = self.discovery.connectServices
            }
        }
        if !CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-test") }) {
            if !active { discovery.start() }
            wifiMonitor.pathUpdateHandler = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hotspotGateway = LocalAddress.defaultGatewayIPv4()
                }
            }
            wifiMonitor.start(queue: .global(qos: .utility))
        }

        #if targetEnvironment(simulator)
        // No phone can be cabled to a simulator, and the Mac's wired LAN must not be scanned.
        #else
        if !CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-test") }) {
            usbMonitor.pathUpdateHandler = { [weak self] path in Task { @MainActor in self?.usbPathChanged(path) } }
            usbMonitor.start(queue: .global(qos: .userInitiated))
        }
        #endif
    }

    /// Phone plugged in with USB (NCM) tethering: find its ADB port on the cable link and connect.
    private func usbPathChanged(_ path: NWPath) {
        guard path.status == .satisfied, !active, !usbScanning,
              let name = path.availableInterfaces.first(where: { $0.type == .wiredEthernet })?.name,
              let own = ipv4Address(interface: name) else { return }
        usbScanning = true
        findAdbPort(own: own) { [weak self] found in Task { @MainActor in
            guard let self else { return }; self.usbScanning = false
            guard let found, !self.active else { return }
            // A cable link never needs the saved profile's proxy, and must not overwrite that saved profile.
            self.host = found; self.port = "5555"; self.profile.proxy.enabled = false; self.detachDraft(); self.connect()
        } }
    }

    func hostBinding() -> Binding<String> {
        Binding(get: { self.host }, set: {
            if self.host != $0 {
                self.host = $0
                if self.profile.servicePrefix.isEmpty && self.profile.deviceGuid.isEmpty {
                    self.detachDraft()
                }
            }
        })
    }

    func portBinding() -> Binding<String> {
        Binding(get: { self.port }, set: {
            if self.port != $0 {
                self.port = $0
                if self.profile.servicePrefix.isEmpty && self.profile.deviceGuid.isEmpty {
                    self.detachDraft()
                }
            }
        })
    }

    func desktopDpiBinding() -> Binding<String> {
        Binding(get: { self.desktopDpi }, set: { value in
            self.desktopDpi = value
            if let parsed = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed == 0 || (160...480).contains(parsed) {
                self.profile.desktopDpi = parsed
            }
        })
    }

    func setDesktopDpi(_ dpi: Int) {
        let clamped = dpi == 0 ? 0 : max(160, min(480, dpi))
        profile.desktopDpi = clamped
        desktopDpi = String(clamped)
        if active { persistRuntime() }
    }

    func scrollSpeedBinding() -> Binding<Double> {
        Binding(get: { self.profile.scrollSpeed }, set: { value in
            let clamped = max(0.25, min(3.0, value))
            guard self.profile.scrollSpeed != clamped else { return }
            self.profile.scrollSpeed = clamped
            if self.active { self.persistRuntime() }
        })
    }

    func refreshDiscovery() {
        hotspotGateway = LocalAddress.defaultGatewayIPv4()
        discovery.restart()
    }

    func connectToDiscovered(_ service: AdbService) {
        guard !active else { return }
        let prefix = service.servicePrefix
        if !prefix.isEmpty, let matched = profiles.first(where: { !$0.servicePrefix.isEmpty && $0.servicePrefix == prefix }) {
            apply(matched)
        }
        host = service.host
        port = String(service.port)
        profile.host = service.host
        profile.port = service.port
        if !prefix.isEmpty { profile.servicePrefix = prefix }
        connect()
    }

    func connectToHotspotGateway() {
        guard !active else { return }
        let gateway = hotspotGateway ?? LocalAddress.defaultGatewayIPv4()
        hotspotGateway = gateway
        guard let gateway, !gateway.isEmpty else {
            notice = L("未检测到热点网关地址", "No hotspot gateway address detected")
            return
        }
        host = gateway
        port = "5555"
        profile.proxy.enabled = false
        connect()
    }

    func applyPairedDevice(host: String, port: String, guid: String, servicePrefix: String) {
        if !servicePrefix.isEmpty, let matched = profiles.first(where: { !$0.servicePrefix.isEmpty && $0.servicePrefix == servicePrefix }) {
            apply(matched)
        } else if !guid.isEmpty, let matched = profiles.first(where: { !$0.deviceGuid.isEmpty && $0.deviceGuid == guid }) {
            apply(matched)
        }
        self.host = host
        self.port = port
        if !guid.isEmpty { profile.deviceGuid = guid }
        if !servicePrefix.isEmpty { profile.servicePrefix = servicePrefix }
    }

    func newProfile() { apply(Profile.dex); do { try persist() } catch { notice = userMessage(error) } }
    private func detachDraft() { profile.name = ""; profile.id = UUID() }
    func proxyString(_ path: WritableKeyPath<ProxySettings, String>) -> Binding<String> {
        Binding(get: { self.profile.proxy[keyPath:path] }, set: { value in
            guard self.profile.proxy[keyPath:path] != value else { return }
            if path == \.type {
                let old = self.profile.proxy.type == "https" ? "443" : self.profile.proxy.type == "http" ? "8080" : "1080"
                if self.proxyPort == old { self.proxyPort = value == "https" ? "443" : value == "http" ? "8080" : "1080" }
            }
            self.profile.proxy[keyPath:path] = value; if self.profile.proxy.enabled { self.detachDraft() }
        })
    }
    func proxyEnabled() -> Binding<Bool> { Binding(get: { self.profile.proxy.enabled }, set: { self.profile.proxy.enabled = $0; self.detachDraft() }) }
    func proxyPortBinding() -> Binding<String> { Binding(get: { self.proxyPort }, set: { self.proxyPort = $0; if self.profile.proxy.enabled { self.detachDraft() } }) }

    private func draft() throws -> Profile {
        guard let port = Int(port), let size = Int(size), let bitrate = Int(bitrate), let fps = Int(fps),
              let parsedDpi = Int(desktopDpi.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ScrcpyError.message(L("端口与画面参数必须是整数", "Port and video values must be integers"))
        }
        guard parsedDpi == 0 || (160...480).contains(parsedDpi) else {
            throw ScrcpyError.message(L("DPI 需为 0（自动）或 160–480", "DPI must be 0 (auto) or 160–480"))
        }
        var value = profile; value.proxy.port = Int(proxyPort) ?? 0
        // Start the DeX display at this screen's native physical pixels matching current orientation.
        let screen = UIScreen.main, native = screen.nativeBounds
        let longPx = Int(max(native.width, native.height)) / 8 * 8
        let shortPx = Int(min(native.width, native.height)) / 8 * 8
        let px = landscape ? (longPx, shortPx) : (shortPx, longPx)
        let resolvedDpi = parsedDpi == 0 ? Int(screen.nativeScale * 190) : parsedDpi
        value.desktopDpi = parsedDpi
        value.desktopSize = "\(px.0)x\(px.1)/\(resolvedDpi)"
        value.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.port = port; value.maxSize = size; value.bitrate = bitrate; value.fps = fps
        try value.validate(); return value
    }

    func quality(_ index: Int) {
        guard (0...3).contains(index) else { return }
        size = ["1024","1600","2400","2400"][index]
        bitrate = ["2","6","24","36"][index]
        fps = ["30","60","60","120"][index]
        profile.codec = ["h264","h264","h265","h265"][index]
    }

    var qualityName: String {
        let values = [("1024","2","30","h264"),("1600","6","60","h264"),("2400","24","60","h265"),("2400","36","120","h265")]
        if let i = values.firstIndex(where: { $0 == (size,bitrate,fps,profile.codec) }) {
            return [L("省流","Economy"),L("均衡","Balanced"),L("高清","High"),L("高刷","120Hz")][i]
        }
        return L("自定义","Custom")
    }

    func apply(_ value: Profile) {
        profile = value; proxyPort = String(value.proxy.port); host = value.host; port = String(value.port)
        size = String(value.maxSize); bitrate = String(value.bitrate); fps = String(value.fps)
        desktopDpi = String(value.desktopDpi)
    }

    @discardableResult func save(name: String) -> Bool {
        do {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines); guard !name.isEmpty else { throw ScrcpyError.message(L("请输入配置名称", "Enter a profile name")) }
            var value = try draft(); value.name = name
            if let old = profiles.first(where: { $0.name == name }) { value.id = old.id }
            profiles.removeAll { $0.id == value.id || $0.name == name }; profiles.append(value); profile = value; try persist(); return true
        } catch { notice = userMessage(error); return false }
    }
    func delete(_ value: Profile) { profiles.removeAll { $0.id == value.id }; if profile.id == value.id { profile.name = ""; profile.id = UUID() }; do { try persist() } catch { notice = userMessage(error) } }
    private func persist() throws { guard let store else { throw ScrcpyError.message(L("配置存储不可用", "Profile storage unavailable")) }; try store.save(SavedProfiles(last: profile, profiles: profiles)) }
    private func persistRuntime() {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile }
        do { try persist() } catch { notice = userMessage(error) }
    }
    func option(_ keyPath: WritableKeyPath<Profile, Bool>) -> Binding<Bool> { Binding(get: { self.profile[keyPath: keyPath] }, set: { self.setOption(keyPath, value: $0) }) }
    func setOption(_ keyPath: WritableKeyPath<Profile, Bool>, value: Bool) {
        if keyPath == \.forwardMic, value && active {
            let token = generation
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] allowed in Task { @MainActor in
                guard let self, self.generation == token, self.active else { return }
                if allowed { self.applyOption(keyPath, value: true) } else { self.notice = L("录音权限被拒绝，麦克风保持关闭", "Microphone permission denied; forwarding stays off") }
            } }; return
        }
        applyOption(keyPath, value: value)
    }
    private func applyOption(_ keyPath: WritableKeyPath<Profile, Bool>, value: Bool) {
        if profile.viewOnly && (keyPath == \.forwardMic || keyPath == \.syncRotation) && active { return }
        profile[keyPath: keyPath] = value
        guard active else { return }
        switch keyPath {
        case \.forwardAudio where profile.inputOnly, \.forwardMic where profile.inputOnly: break  // no audio in keyboard-and-mouse-only
        case \.forwardAudio: audio?.configure(playback: profile.forwardAudio, microphone: profile.forwardMic && !profile.viewOnly); session?.setAudio(value)
        case \.forwardMic: audio?.configure(playback: profile.forwardAudio, microphone: profile.forwardMic && !profile.viewOnly); session?.setMicrophone(value)
        case \.syncRotation: session?.setSyncRotation(value)
        case \.stayAwake: session?.setAwake(value)
        case \.showNavigation: cancelInput?()
        case \.showHud: session?.setTelemetryEnabled(value)
        default: break
        }
        persistRuntime()
    }

    func connect() {
        guard !active else { return }
        do {
            let value = try draft()
            if value.forwardMic && !value.viewOnly && !value.inputOnly {
                let token = generation
                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] allowed in Task { @MainActor in
                    guard let self, !self.active, self.generation == token else { return }
                    if allowed { self.begin(value) } else { self.notice = L("请允许录音，或关闭麦克风转发后连接", "Allow microphone access, or turn forwarding off to connect") }
                } }
            } else { begin(value) }
        } catch { notice = userMessage(error) }
    }

    private func begin(_ value: Profile, isReconnect: Bool = false) {
        do {
            guard let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: "jar") else { throw ScrcpyError.message(L("缺少远端服务资源，请先运行构建脚本", "Missing Android services; run the resource preparation script")) }
            let core = try ScrcpySession(profile: value, identity: AdbIdentity(), serverURL: server, microphoneURL: Bundle.main.url(forResource: "microphone-server", withExtension: "jar") ?? server, clientName: localName)
            generation = UUID(); let token = generation
            profile = value; if value.viewOnly { profile.forwardMic = false }
            if !isReconnect {
                reconnecting = false; reconnectAttempt = 0; wasReadyBeforeDrop = false
                userSetRemoteScreen = false; remoteScreenOff = false
                liveFps = 0; liveMbps = 0; liveBattery = nil; liveTempC = nil
            }
            try persist()

            let renderer = VideoRenderer(codec: value.codec), audio = AudioBridge()
            self.renderer = renderer; self.audio = audio; session = core
            active = true; ready = false
            status = isReconnect ? L("正在重连…", "Reconnecting…") : L("正在连接…", "Connecting…")
            if !isReconnect { notice = nil; keyboardVisible = false }

            if AVPictureInPictureController.isPictureInPictureSupported() {
                let controller = AVPictureInPictureController(contentSource: AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: renderer.layer, playbackDelegate: self))
                controller.delegate = self; pipController = controller
            } else { pipController = nil }
            UIApplication.shared.isIdleTimerDisabled = true
            updateProMotion(fps: value.fps, enabled: !value.inputOnly)

            renderer.onFirstFrame = { [weak self] in Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.ready = true
                self.wasReadyBeforeDrop = true
                self.reconnecting = false
                self.reconnectAttempt = 0
                self.reconnectWork?.cancel(); self.reconnectWork = nil
                self.discovery.stop()
                if !self.userSetRemoteScreen {
                    self.remoteScreenOff = self.profile.desktop && !self.profile.viewOnly
                }
                self.status = self.profile.viewOnly ? L("仅观看","View only") : L("已连接","Connected")
                #if DEBUG
                if CommandLine.arguments.contains("--ui-test-screen-cycle") {
                    for (delay,on) in [(2.0,false),(10.0,true)] {
                        DispatchQueue.main.asyncAfter(deadline:.now()+delay) { [weak self] in
                            guard let self, self.generation == token, self.ready else { return }
                            self.setRemoteScreen(on:on)
                        }
                    }
                }
                #endif
            } }
            renderer.onError = { [weak self] error in Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.handleSessionFailure(ScrcpyError.message(error))
            } }
            renderer.onStats = { [weak self] fps, mbps in Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.liveFps = fps
                self.liveMbps = mbps
            } }

            core.onVideo = { [weak self] frame in
                if let self {
                    self.frameTimeLock.lock()
                    self.lastVideoFrameTime = CFAbsoluteTimeGetCurrent()
                    self.frameTimeLock.unlock()
                }
                renderer.consume(frame)
            }
            core.onAudioCodec = { [weak audio] codec in audio?.setCodec(codec) }
            core.onAudio = { audio.consume($0, configuration: $1) }
            core.onSize = { [weak self] w,h in Task { @MainActor in guard let self, self.generation == token else { return }; self.cancelInput?(); self.videoWidth = w; self.videoHeight = h } }
            core.onReady = { [weak self] name in Task { @MainActor in
                guard let self, self.generation == token else { return }; self.deviceName = name
                if value.inputOnly {
                    self.ready = true; self.wasReadyBeforeDrop = true; self.reconnecting = false; self.reconnectAttempt = 0
                    self.discovery.stop()
                    self.status = L("已连接","Connected"); self.cancelInput?(); self.autoEnterPhone?()
                    if let error = self.audio?.playSilence(true) { self.notice = error }
                }
            } }
            core.onClipboard = { [weak self] text in Task { @MainActor in
                guard let self, self.generation == token, !text.isEmpty else { return }
                if text == self.lastSyncedClipboard { return }
                self.lastSyncedClipboard = text
                UIPasteboard.general.string = text
                self.lastPasteboardChangeCount = UIPasteboard.general.changeCount
            } }
            core.onTelemetry = { [weak self] telemetry in Task { @MainActor in
                guard let self, self.generation == token else { return }
                if let battery = telemetry.batteryPercent { self.liveBattery = battery }
                if let temp = telemetry.tempCelsius { self.liveTempC = temp }
                if let d0 = telemetry.display0Size, d0.0 > 0, d0.1 > 0 {
                    self.display0Size = CGSize(width: d0.0, height: d0.1)
                }
            } }
            core.onPhoneClosed = { [weak self] in Task { @MainActor in guard let self, self.generation == token, self.phoneMode else { return }; self.cancelInput?() } }
            core.onStatus = { [weak self] text in Task { @MainActor in guard let self, self.generation == token, !self.ready else { return }; switch text {
                case "Connecting to ADB · allow debugging on Android": self.status = L("正在连接 ADB · 请在 Android 允许调试","Connecting to ADB · allow debugging on Android")
                case "Preparing remote services": self.status = L("正在准备远端服务","Preparing remote services")
                default: self.status = text.hasPrefix("Receiving ") ? L("正在接收画面","Receiving video") : text
                } } }
            core.onFailure = { [weak self] error in Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.handleSessionFailure(error)
            } }
            core.onWarning = { [weak self] text in Task { @MainActor in guard let self, self.generation == token else { return }; self.notice = text } }
            core.onSettingFailed = { [weak self, weak core] _ in Task { @MainActor in
                guard let self, let core, self.generation == token else { return }
                self.profile.forwardAudio = core.audioEnabled; self.profile.forwardMic = core.microphoneEnabled
                audio.configure(playback: self.profile.forwardAudio, microphone: self.profile.forwardMic); self.persistRuntime()
            } }

            audio.onPCM = { [weak core] in core?.microphonePCM($0) }
            audio.onFailure = { [weak self] message,mic in Task { @MainActor in
                guard let self, self.generation == token else { return }; self.notice = message
                self.applyOption(mic ? \.forwardMic : \.forwardAudio, value: false)
            } }
            audio.configure(playback: value.forwardAudio && !value.inputOnly, microphone: value.forwardMic && !value.viewOnly && !value.inputOnly)
            core.setTelemetryEnabled(value.showHud)
            core.orientation(landscape: landscape); core.start()

            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard let self, self.generation == token, !self.ready else { return }
                self.handleSessionFailure(ScrcpyError.message(L("等待远端画面超时", "Timed out waiting for decoded video")))
            }
        } catch {
            if isReconnect { disconnect(message: userMessage(error)) }
            else { notice = userMessage(error) }
        }
    }

    private func updateProMotion(fps: Int, enabled: Bool) {
        proMotionLink?.invalidate()
        proMotionLink = nil
        guard enabled && fps > 60 else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(), selector: #selector(DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        proMotionLink = link
    }

    private func isAuthFailure(_ error: Error) -> Bool {
        if let proxy = error as? ProxyFailure, case .authentication = proxy { return true }
        let lower = error.localizedDescription.lowercased()
        return lower.contains("auth") || lower.contains("cancelled") || lower.contains("denied") || lower.contains("permission")
    }

    private func handleSessionFailure(_ error: Error) {
        let backoff = [1.5, 3.0, 6.0, 10.0]
        let refused = (error as? ScrcpyError)?.isConnectionRefused == true
        let hasMatchedDiscovery = !profile.servicePrefix.isEmpty && discoveredDevices.contains(where: { $0.servicePrefix == profile.servicePrefix })
        let canRetry = active && !isAuthFailure(error) && (wasReadyBeforeDrop || (refused && (hasMatchedDiscovery || !profile.servicePrefix.isEmpty))) && reconnectAttempt < backoff.count

        guard canRetry else {
            disconnect(message: userMessage(error))
            return
        }

        // Tear down dead session resources while staying in MirrorView for automatic backoff reconnect.
        cancelInput?(); resetModifiers?(); phoneMode = false
        let old = session; session = nil; generation = UUID(); ready = false
        _ = audio?.playSilence(false); audio?.stop(); audio = nil; renderer.stop(); old?.disconnect(graceful: false)
        updateProMotion(fps: 60, enabled: false)

        reconnecting = true
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delay = backoff[attempt - 1]
        status = L("连接中断，正在重连 (\(attempt)/\(backoff.count))…", "Reconnecting (\(attempt)/\(backoff.count))…")
        discovery.start()

        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.reconnecting else { return }
            if !self.profile.servicePrefix.isEmpty,
               let fresh = self.discovery.connectServices.first(where: { $0.servicePrefix == self.profile.servicePrefix }) {
                self.host = fresh.host
                self.port = String(fresh.port)
            }
            do {
                let value = try self.draft()
                self.begin(value, isReconnect: true)
            } catch {
                self.disconnect(message: userMessage(error))
            }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelReconnect() {
        reconnectWork?.cancel(); reconnectWork = nil
        reconnecting = false; reconnectAttempt = 0
        disconnect()
    }

    func disconnect(message: String? = nil) {
        reconnectWork?.cancel(); reconnectWork = nil
        backgroundGraceWork?.cancel(); backgroundGraceWork = nil
        endBackgroundTask()
        cancelInput?(); resetModifiers?(); phoneMode = false
        let old = session; session = nil; generation = UUID()
        active = false; ready = false; reconnecting = false; reconnectAttempt = 0
        wasReadyBeforeDrop = false; userSetRemoteScreen = false; remoteScreenOff = false; keyboardVisible = false
        liveFps = 0; liveMbps = 0; liveBattery = nil; liveTempC = nil
        updateProMotion(fps: 60, enabled: false)
        if pipActive || pipStarting { pipController?.stopPictureInPicture() }
        pipActive = false; pipStarting = false; pipController = nil
        _ = audio?.playSilence(false); audio?.stop(); audio = nil; renderer.stop(); old?.disconnect()
        UIApplication.shared.isIdleTimerDisabled = false
        if !CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-test") }) { discovery.start() }
        if let message { notice = message }
    }

    private func checkVideoStall() {
        guard ready, active, profile.desktop, !profile.inputOnly else { return }
        let now = CFAbsoluteTimeGetCurrent()
        frameTimeLock.lock()
        let lastFrame = lastVideoFrameTime
        let lastNotify = lastStallNotifyTime
        let stalled = lastFrame > 0 && (now - lastFrame) > 3.0 && (now - lastNotify) > 5.0
        if stalled { lastStallNotifyTime = now }
        frameTimeLock.unlock()
        if stalled { session?.notifyVideoStall() }
    }

    func orientation(_ landscape: Bool) { guard self.landscape != landscape else { return }; cancelInput?(); resetModifiers?(); self.landscape = landscape; session?.orientation(landscape: landscape) }
    func rotate(right: Bool) { cancelInput?(); session?.rotate(right: right) }
    /// Set by the canvas while the mouse and keyboard drive the phone's own screen; keys follow it there.
    @Published var phoneMode = false
    var phoneAvailable: Bool { session?.phoneReady == true }
    func ensurePhone() { session?.ensurePhone() }
    func key(_ code: UInt32, meta: UInt32 = 0) { checkVideoStall(); if phoneMode || profile.inputOnly { session?.sendPhone(Control.chord(code, meta: meta)) } else if !profile.viewOnly { session?.key(code, meta: meta) } }
    func keyEvent(_ action: UInt8, code: UInt32, meta: UInt32, repeat count: UInt32 = 0) {
        checkVideoStall()
        let bytes = Control.key(action: action, code: code, meta: meta, repeat: count)
        if phoneMode || profile.inputOnly { session?.sendPhone(bytes) } else if !profile.viewOnly { session?.send(bytes) }
    }
    func setDeXUhidKeyboard(_ enabled: Bool) { guard !profile.viewOnly else { return }; session?.setDeXUhidKeyboard(enabled) }
    func sendUhidKeyboard(modifiers: UInt8, keys: [UInt8]) { guard !profile.viewOnly else { return }; checkVideoStall(); session?.sendUhidKeyboard(modifiers: modifiers, keys: keys) }
    func setGamepad(_ enabled: Bool) { guard !profile.viewOnly else { return }; session?.setGamepad(enabled) }
    func sendGamepad(report: Data) { guard !profile.viewOnly else { return }; session?.sendGamepad(report: report) }
    func phoneReport(_ bytes: Data) { session?.sendPhone(bytes) }
    func phoneMouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int = 0) { session?.phoneMouse(buttons: buttons, dx: dx, dy: dy, wheel: wheel) }
    /// The phone's panel has to be lit to use it; this also stops the watchdog from turning it off again.
    func setPhoneKeyboard(_ on: Bool) { session?.setPhoneKeyboard(on) }
    func phoneScreenOn() {
        userSetRemoteScreen = true
        remoteScreenOff = false
        // Keyboard-and-mouse-only has no main control channel; WAKEUP through the phone channel lights the panel.
        if profile.inputOnly { session?.sendPhone(Control.chord(224)) } else { session?.setDisplayPower(true) }
    }
    func mouse(_ action: UInt8, x: Int, y: Int, actionButton: UInt32, buttons: UInt32) {
        checkVideoStall()
        let packet = Control.touch(action: action, pointer: Control.mousePointer, x: x, y: y, width: videoWidth, height: videoHeight, pressure: action == 1 ? 0 : 1, actionButton: actionButton, buttons: buttons)
        if action == 2 || action == 7 { session?.sendMouseMove(packet) } else { session?.send(packet) }
    }
    func mouseMove(_ action: UInt8, x: Int, y: Int, actionButton: UInt32, buttons: UInt32) {
        checkVideoStall()
        session?.sendMouseMove(Control.touch(action: action, pointer: Control.mousePointer, x: x, y: y, width: videoWidth, height: videoHeight, pressure: action == 1 ? 0 : 1, actionButton: actionButton, buttons: buttons))
    }
    func stylus(_ action: UInt8, x: Int, y: Int, pressure: Double, buttons: UInt32) {
        checkVideoStall()
        let packet = Control.touch(action: action, pointer: Control.stylusPointer, x: x, y: y, width: videoWidth, height: videoHeight, pressure: pressure, actionButton: 0, buttons: buttons)
        if action == 2 || action == 7 { session?.sendMouseMove(packet) } else { session?.send(packet) }
    }
    func scroll(x: Int, y: Int, h: Double, v: Double, buttons: UInt32 = 0) {
        checkVideoStall()
        session?.send(Control.scroll(x: x, y: y, width: videoWidth, height: videoHeight, h: h, v: v, buttons: buttons))
    }
    func resizeDisplay(width: Int, height: Int) { session?.resizeDisplay(width: width, height: height) }
    func touch(_ action: UInt8, pointer: UInt64, x: Int, y: Int, pressure: Double) {
        checkVideoStall()
        let packet = Control.touch(action: action, pointer: pointer, x: x, y: y, width: videoWidth, height: videoHeight, pressure: pressure)
        if action == 2 { session?.sendMouseMove(packet) } else { session?.send(packet) }
    }
    func expandNotifications() { guard !profile.viewOnly else { return }; cancelInput?(); session?.expandNotifications() }
    func expandSettings() { guard !profile.viewOnly else { return }; cancelInput?(); session?.expandSettings() }
    func setRemoteScreen(on: Bool) {
        guard ready, !profile.viewOnly else { return }
        #if DEBUG
        DisplayControlTrace.record("button targetOn=\(on) session=\(session != nil)")
        #endif
        userSetRemoteScreen = true
        cancelInput?(); remoteScreenOff = !on; session?.setDisplayPower(on)
    }
    func pressRemotePowerKey() {
        guard ready, !profile.viewOnly else { return }
        userSetRemoteScreen = true
        cancelInput?(); remoteScreenOff = false; session?.pressPowerKey()
    }
    func navigate(_ edge: Int) { switch edge { case 0,1: key(4); case 2: key(3); default: expandSettings() } }
    func text(_ text: String) {
        do {
            lastSyncedClipboard = text
            if phoneMode || profile.inputOnly { session?.sendPhone(try Control.paste(text)) }
            else { try session?.paste(text) }
        } catch { notice = userMessage(error) }
    }
    func paste() { syncLocalClipboardToRemote(paste: true) }

    func syncLocalClipboardToRemote(paste: Bool) {
        guard active, !profile.viewOnly else { return }
        if !paste && UIPasteboard.general.changeCount == lastPasteboardChangeCount { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        let count = UIPasteboard.general.changeCount
        if !paste && text == lastSyncedClipboard {
            lastPasteboardChangeCount = count
            return
        }
        lastSyncedClipboard = text
        lastPasteboardChangeCount = count
        do {
            if phoneMode || profile.inputOnly {
                session?.sendPhone(try Control.setClipboard(text, paste: paste))
            } else {
                try session?.setClipboard(text, paste: paste)
            }
        } catch { notice = userMessage(error) }
    }

    func captureScreenshot() {
        guard let img = renderer.captureCurrentFrame() else {
            notice = L("当前没有可截取的画面", "No video frame available to capture")
            return
        }
        UIPasteboard.general.image = img
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
        notice = L("已保存截图到相册与剪贴板", "Screenshot saved to Photos & clipboard")
    }

    func sendFiles(_ urls: [URL]) {
        guard active, session != nil else {
            notice = L("未连接到设备", "Not connected to a device")
            return
        }
        for url in urls {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let filename = url.lastPathComponent
                    Task { @MainActor [weak self] in
                        self?.sendFileData(filename: filename, data: data)
                    }
                } catch {
                    Task { @MainActor [weak self] in
                        self?.notice = L("无法读取文件：", "Cannot read file: ") + error.localizedDescription
                    }
                }
            }
        }
    }

    func sendFileData(filename: String, data: Data) {
        guard active, let session else {
            notice = L("未连接到设备", "Not connected to a device")
            return
        }
        let token = generation
        notice = L("正在发送 ", "Sending ") + filename + "…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let remotePath = try session.pushFileToDownloads(filename: filename, data: data)
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    self.notice = L("已发送至：", "Saved to: ") + remotePath
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    self.notice = L("发送文件失败：", "File transfer failed: ") + error.localizedDescription
                }
            }
        }
    }

    func toggleKeyboard() { cancelInput?(); resetModifiers?(); keyboardVisible.toggle() }
    func zoom(_ command: ZoomCommand) { zoomCommand?(command) }
    func togglePip() { if pipActive { stopPip() } else { startPip() } }
    func startPip() {
        // 画中画要求播放类音频会话；无声/无麦时先同步激活，确保 isPictureInPicturePossible 判定正确。
        if !profile.forwardAudio && !(profile.forwardMic && !profile.viewOnly) {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback); try? session.setActive(true)
        }
        audio?.setKeepAlive(true)
        guard let pipController, pipController.isPictureInPicturePossible else { audio?.setKeepAlive(false); notice = L("画中画不可用", "Picture in picture unavailable"); return }
        zoomCommand?(.fit)
        pipStarting = true
        pipController.startPictureInPicture()
    }
    func stopPip() {
        guard let pipController else { return }
        pipController.stopPictureInPicture()
        audio?.setKeepAlive(false)
    }

    func handleBackground() {
        // Keyboard-and-mouse-only stays connected in the background, so switching back is instant.
        if active && profile.inputOnly { return }
        guard active, !pipActive, !pipStarting else { return }
        backgroundGraceWork?.cancel()
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DexPadBackgroundGrace") { [weak self] in
            Task { @MainActor [weak self] in self?.expireBackgroundGrace(immediate: true) }
        }
        guard backgroundTask != .invalid else {
            backgroundDisconnect()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.expireBackgroundGrace(immediate: false) }
        backgroundGraceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func expireBackgroundGrace(immediate: Bool) {
        backgroundGraceWork?.cancel(); backgroundGraceWork = nil
        let task = backgroundTask
        backgroundTask = .invalid
        if active && !pipActive && !pipStarting && !profile.inputOnly {
            backgroundDisconnect()
        }
        if task != .invalid {
            if immediate || UIApplication.shared.backgroundTimeRemaining <= 3 {
                UIApplication.shared.endBackgroundTask(task)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    UIApplication.shared.endBackgroundTask(task)
                }
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    func backgroundDisconnect() {
        reconnectOnForeground = true
        disconnect(message: L("已离开远控界面，连接结束", "Left the remote screen; connection closed"))
    }

    func handleForeground() {
        backgroundGraceWork?.cancel(); backgroundGraceWork = nil
        endBackgroundTask()
        hotspotGateway = LocalAddress.defaultGatewayIPv4()
        if pipActive { stopPip() }
        if reconnectOnForeground && !active { reconnectOnForeground = false; connect() }
        else { reconnectOnForeground = false }
        if !active && !CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-test") }) {
            discovery.start()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, pictureInPictureController === self.pipController else { return }
            self.pipActive = true; self.pipStarting = false
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, pictureInPictureController === self.pipController else { return }
            self.pipActive = false; self.pipStarting = false; self.audio?.setKeepAlive(false)
            if UIApplication.shared.applicationState == .background { self.backgroundDisconnect() }
        }
    }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, pictureInPictureController === self.pipController else { return }
            self.pipActive = false; self.pipStarting = false; self.audio?.setKeepAlive(false)
            if UIApplication.shared.applicationState == .background { self.backgroundDisconnect() }
            else { self.notice = L("画中画启动失败", "Picture in picture failed to start") }
        }
    }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) { completionHandler(true) }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange { CMTimeRange(start: .zero, duration: .positiveInfinity) }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }
}

private func ipv4Address(interface: String) -> UInt32? {
    var list: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&list) == 0 else { return nil }; defer { freeifaddrs(list) }
    var item = list
    while let entry = item?.pointee { defer { item = entry.ifa_next }
        guard String(cString: entry.ifa_name) == interface, let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
        let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        if value >> 16 != 0xa9fe { return value }  // skip 169.254.x.x, which shows before DHCP answers
    }
    return nil
}

/// Probes every host on the cable's subnet for port 5555, 32 at a time with a 1 s timeout each;
/// the first one that accepts is the phone.
// ponytail: assumes Android's /24 tether subnet; read the netmask if a host ever uses a wider one.
private func findAdbPort(own: UInt32, done: @escaping (String?) -> Void) {
    let queue = DispatchQueue(label: "usb-scan"); var finished = false
    var pending = (UInt32(1)...254).filter { $0 != own & 0xff }.map { own & 0xffffff00 | $0 }
    var running: [NWConnection] = []
    let parameters = NWParameters.tcp; parameters.requiredInterfaceType = .wiredEthernet
    func stop(_ connection: NWConnection) { connection.stateUpdateHandler = nil; connection.cancel(); running.removeAll { $0 === connection } }
    func finish(_ host: String?) { guard !finished else { return }; finished = true; running.forEach(stop); pending.removeAll(); done(host) }
    func next() {
        guard !finished else { return }
        guard !pending.isEmpty else { if running.isEmpty { finish(nil) }; return }
        let value = pending.removeFirst(), host = "\(value >> 24).\(value >> 16 & 0xff).\(value >> 8 & 0xff).\(value & 0xff)"
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 5555, using: parameters)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(host)
            case .waiting, .failed: stop(connection); next()
            default: break
            }
        }
        running.append(connection); connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1) { if running.contains(where: { $0 === connection }) { stop(connection); next() } }
    }
    queue.async { for _ in 0..<32 { next() } }
}
