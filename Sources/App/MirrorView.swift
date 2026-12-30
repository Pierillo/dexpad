import SwiftUI
import UniformTypeIdentifiers

struct MirrorView: View {
    @ObservedObject var model: AppModel
    let showSettings: () -> Void, showText: () -> Void
    @State private var confirmDisconnect = false
    @State private var showHelp = false
    @State private var showFilePicker = false

    private func icon(_ symbol: String, name: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 42, height: 42)
                .foregroundStyle((id == "keyboard" && model.keyboardVisible) || (id == "phoneMode" && model.phoneMode) ? Theme.accent : .white)
                .background(Theme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }.accessibilityLabel(name).accessibilityIdentifier(id)
    }

    private var back: some View { icon("chevron.left", name: L("返回", "Back"), id: "navBack") { model.key(4) } }
    private var home: some View { icon("house", name: "Home", id: "navHome") { model.key(3) } }
    private var recent: some View { icon("square.on.square", name: L("最近任务", "Recents"), id: "navRecent") { model.key(187) } }
    private var keyboard: some View { icon("keyboard", name: L("虚拟键盘", "Virtual keyboard"), id: "keyboard") { model.toggleKeyboard() } }
    private var phone: some View { icon("iphone", name: L("手机屏幕", "Phone screen"), id: "phoneMode") { model.togglePhoneInput?() }.disabled(model.profile.viewOnly) }
    /// Phone-screen controls: DeX on an iPad, or keyboard-and-mouse-only.
    private var phoneControls: Bool { (model.profile.desktop || model.profile.inputOnly) && UIDevice.current.userInterfaceIdiom == .pad }
    private var help: some View {
        icon("questionmark.circle", name: L("快捷键", "Keyboard shortcuts"), id: "shortcutHelp") { model.cancelInput?(); showHelp = true }
    }
    private var settings: some View { icon("gearshape", name: L("远控设置", "Remote settings"), id: "runtimeSettings") { model.cancelInput?(); showSettings() } }

    private var status: some View {
        Text((model.ready ? "● " : "") + model.status + (model.deviceName.isEmpty ? "" : "\n" + model.deviceName))
            .font(.system(size: 10)).foregroundStyle(model.ready ? Theme.accent : Theme.muted).multilineTextAlignment(.center).lineLimit(5).minimumScaleFactor(0.6)
            .accessibilityIdentifier("connectionState").accessibilityValue(model.ready ? "ready" : "connecting")
    }

    private var hudText: String {
        var parts = [
            "\(Int(model.liveFps.rounded())) fps",
            String(format: "%.1f Mbps", model.liveMbps)
        ]
        if let battery = model.liveBattery {
            parts.append("S25 \(battery)%")
        }
        if let temp = model.liveTempC {
            parts.append("\(Int(temp.rounded()))°C")
        }
        return parts.joined(separator: " · ")
    }

    private func canvas(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        RemoteCanvas(model: model).id(ObjectIdentifier(model.renderer)).clipped().overlay {
            if model.ready && model.profile.inputOnly { InputOnlyPanel(onFold: model.phoneMode) }
            if model.reconnecting {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.accent)
                    Text(L("正在重连…（第 \(model.reconnectAttempt) 次）", "Reconnecting… (attempt \(model.reconnectAttempt))"))
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    Button(L("取消", "Cancel")) { model.cancelReconnect() }
                        .buttonStyle(AppButton())
                        .frame(maxWidth: 160)
                        .accessibilityIdentifier("cancelReconnect")
                }
                .padding(20)
                .background(Theme.card.opacity(0.94))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .padding(24)
            } else if !model.ready {
                VStack(spacing: 10) {
                    ProgressView().tint(Theme.accent)
                    Text(L("正在连接，请在远端允许调试", "Connecting · allow debugging on Android"))
                        .font(.system(size: 11)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                }.padding()
            }
        }.overlay(alignment: .topLeading) {
            if model.profile.showHud && model.ready {
                Text(hudText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .padding(.top, max(topInset, 20) + 6)
                    .padding(.leading, 14)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("telemetryHud")
            }
        }.overlay {
            FloatingTray(
                model: model,
                showText: showText,
                showDisconnect: { model.cancelInput?(); confirmDisconnect = true },
                showSettings: { model.cancelInput?(); showSettings() },
                showHelp: { model.cancelInput?(); showHelp = true },
                showFilePicker: { model.cancelInput?(); showFilePicker = true },
                phoneControls: phoneControls,
                topInset: max(topInset, 16),
                bottomInset: max(bottomInset, 16)
            )
        }
    }

    var body: some View {
        // Outer GeometryReader captures real safe-area insets (top iPadOS ••• pill, rounded corners) before ignoresSafeArea.
        GeometryReader { safeProxy in
            let safeTop = safeProxy.safeAreaInsets.top
            let safeBottom = safeProxy.safeAreaInsets.bottom
            GeometryReader { geometry in
                let landscape = geometry.size.width > geometry.size.height
                Group {
                    if model.profile.desktop {
                        ZStack(alignment: .top) {
                            Group {
                                if landscape {
                                    HStack(spacing: 0) {
                                        canvas(topInset: safeTop, bottomInset: safeBottom).frame(maxWidth: .infinity, maxHeight: .infinity)
                                        if model.keyboardVisible && !model.profile.viewOnly {
                                            VirtualKeyboard(model: model, showText: showText, compact: true).frame(width: min(380, geometry.size.width * 0.45))
                                        }
                                    }
                                } else {
                                    VStack(spacing: 0) {
                                        canvas(topInset: safeTop, bottomInset: safeBottom).frame(maxWidth: .infinity, maxHeight: .infinity)
                                        if model.keyboardVisible && !model.profile.viewOnly {
                                            VirtualKeyboard(model: model, showText: showText).padding(.horizontal, 4).padding(.top, 4)
                                        }
                                    }
                                }
                            }
                            if model.notice != nil {
                                NoticeBanner(model: model)
                                    .padding(.horizontal, 14)
                                    .padding(.top, max(safeTop, 20) + 8)
                            }
                        }
                    } else {
                        VStack(spacing: 0) {
                            if model.notice != nil {
                                NoticeBanner(model: model).padding(.horizontal, 10).padding(.bottom, 6)
                            }
                            if landscape {
                                HStack(spacing: 6) {
                                    status.frame(width: 44).padding(.vertical, 22)
                                    canvas(topInset: safeTop, bottomInset: safeBottom).frame(maxWidth: .infinity, maxHeight: .infinity)
                                    if model.keyboardVisible && !model.profile.viewOnly {
                                        VirtualKeyboard(model: model, showText: showText, compact: true).frame(width: min(380, geometry.size.width * 0.45))
                                    }
                                    VStack(spacing: 7) {
                                        Spacer(minLength: 0)
                                        if model.profile.showNavigation { back; home; recent }
                                        keyboard.disabled(model.profile.viewOnly)
                                        if phoneControls { phone; help }
                                        settings
                                        Spacer(minLength: 0)
                                    }.padding(.vertical, 8)
                                }.padding(.horizontal, 5)
                            } else {
                                canvas(topInset: safeTop, bottomInset: safeBottom).frame(maxWidth: .infinity, maxHeight: .infinity)
                                if model.keyboardVisible && !model.profile.viewOnly {
                                    VirtualKeyboard(model: model, showText: showText).padding(.horizontal, 4).padding(.top, 4)
                                }
                                ZStack {
                                    HStack {
                                        status.frame(width: 74); Spacer()
                                        HStack(spacing: 4) {
                                            keyboard.disabled(model.profile.viewOnly)
                                            if phoneControls { phone; help }
                                            settings
                                        }
                                    }
                                    if model.profile.showNavigation { HStack(spacing: 4) { back; home; recent } }
                                }.frame(height: 50).padding(.horizontal, 6).padding(.top, 3)
                            }
                        }
                        .padding(.top, landscape ? 0 : max(safeTop, 24))
                    }
                }
                .onAppear { model.orientation(landscape) }
                .onChange(of: landscape) { model.orientation($0) }
            }
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
        }
        .popover(isPresented: $showHelp) { ShortcutHelp() }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                model.sendFiles(urls)
            }
        }
        .overlay {
            if confirmDisconnect {
                ConfirmCard(
                    title: L("断开连接？", "Disconnect?"),
                    message: L("确认结束当前远控会话。", "End this remote-control session?"),
                    actionTitle: L("确认断开", "Disconnect"),
                    cancel: { confirmDisconnect = false },
                    action: { confirmDisconnect = false; model.disconnect() }
                )
            }
        }
    }
}

/// Keyboard-and-mouse-only has no video; this says where the mouse and keyboard go.
private struct InputOnlyPanel: View {
    let onFold: Bool
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: onFold ? "keyboard.badge.ellipsis" : "cursorarrow.click").font(.system(size: 44, weight: .light)).foregroundStyle(onFold ? Theme.accent : Theme.muted)
            Text(onFold ? "Keyboard and mouse → phone" : "Click to control the phone").font(.system(size: 20, weight: .semibold))
            Text(onFold ? "Switch apps (⌘ Tab) to get them back on the iPad." : "Or switch back to DexPad.").font(.system(size: 13)).foregroundStyle(Theme.muted)
        }.multilineTextAlignment(.center).padding().allowsHitTesting(false)
    }
}

/// What the phone and DeX keys do; iPadOS keeps some Cmd shortcuts for itself, so DexPad maps its own.
private struct ShortcutHelp: View {
    private let sections: [(String, [(String, String)])] = [
        ("DeX & Mac shortcuts", [
            ("⌘ C / V / X / Z / A", "Mapped to Ctrl (syncs iPad clipboard on ⌘V)"),
            ("⌘ .", "Esc (for keyboards without an Esc key)"),
            ("⌘ alone", "App drawer"),
            ("⌥ Tab", "Switch windows"),
            ("3-finger swipe up", "Recent apps / Mission Control"),
            ("3-finger swipe ← / →", "Switch windows (Alt+Tab)"),
            ("3-finger swipe down", "Home / desktop"),
        ]),
        ("Stylus & Files", [
            ("Apple Pencil", "Pressure-sensitive stylus with palm rejection"),
            ("Drag & drop files", "Uploads directly to Android /sdcard/Download"),
        ]),
        ("Phone screen", [
            ("Phone button", "Mouse and keyboard control the phone's own screen"),
            ("Push left off its edge, or tap iPad", "Back to DeX"),
            ("⌘ .   ⌘ [   ⌘ ⌫", "Back"),
            ("⌘ ↩", "Home"),
        ]),
        ("Kept by iPadOS", [
            ("⌘ H   ⌘ Tab   ⌘ Space", "Never reach the phone"),
        ]),
    ]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(sections, id: \.0) { title, rows in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.headline)
                        ForEach(rows, id: \.0) { keys, action in
                            HStack(alignment: .top) {
                                Text(keys).font(.system(.caption, design: .monospaced)).frame(width: 195, alignment: .leading)
                                Text(action).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }.padding(20)
        }.frame(width: 500, height: 460)
    }
}
