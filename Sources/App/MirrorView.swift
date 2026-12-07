import SwiftUI

struct MirrorView: View {
    @ObservedObject var model: AppModel
    let showSettings: () -> Void, showText: () -> Void
    @State private var confirmDisconnect = false
    @State private var showHelp = false
    private func icon(_ symbol: String, name: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action:action) { Image(systemName:symbol).font(.system(size:19,weight:.medium)).frame(width:42,height:42).foregroundStyle((id == "keyboard" && model.keyboardVisible) || (id == "phoneMode" && model.phoneMode) ? Theme.accent : .white).background(Theme.card).clipShape(RoundedRectangle(cornerRadius:10)) }.accessibilityLabel(name).accessibilityIdentifier(id)
    }
    private var back: some View { icon("chevron.left",name:L("返回","Back"),id:"navBack") { model.key(4) } }
    private var home: some View { icon("house",name:"Home",id:"navHome") { model.key(3) } }
    private var recent: some View { icon("square.on.square",name:L("最近任务","Recents"),id:"navRecent") { model.key(187) } }
    private var keyboard: some View { icon("keyboard",name:L("虚拟键盘","Virtual keyboard"),id:"keyboard") { model.toggleKeyboard() } }
    private var phone: some View { icon("iphone", name: L("手机屏幕", "Phone screen"), id: "phoneMode") { model.togglePhoneInput?() }.disabled(model.profile.viewOnly) }
    /// Phone-screen controls: DeX on an iPad, or keyboard-and-mouse-only.
    private var phoneControls: Bool { (model.profile.desktop || model.profile.inputOnly) && UIDevice.current.userInterfaceIdiom == .pad }
    private var help: some View {
        icon("questionmark.circle", name: L("快捷键", "Keyboard shortcuts"), id: "shortcutHelp") { model.cancelInput?(); showHelp = true }
            .popover(isPresented: $showHelp) { ShortcutHelp() }
    }
    private var settings: some View { icon("gearshape",name:L("远控设置","Remote settings"),id:"runtimeSettings") { model.cancelInput?(); showSettings() } }
    private var status: some View {
        Text((model.ready ? "● " : "") + model.status + (model.deviceName.isEmpty ? "" : "\n"+model.deviceName))
            .font(.system(size:10)).foregroundStyle(model.ready ? Theme.accent : Theme.muted).multilineTextAlignment(.center).lineLimit(5).minimumScaleFactor(0.6)
            .accessibilityIdentifier("connectionState").accessibilityValue(model.ready ? "ready" : "connecting")
    }
    private var canvas: some View {
        RemoteCanvas(model:model).clipped().overlay {
            if model.ready && model.profile.inputOnly { InputOnlyPanel(onFold: model.phoneMode) }
            if !model.ready { VStack(spacing:10) { ProgressView().tint(Theme.accent); Text(L("正在连接，请在远端允许调试","Connecting · allow debugging on Android")).font(.system(size:11)).foregroundStyle(Theme.muted).multilineTextAlignment(.center) }.padding() }
        }.overlay {
            FloatingTray(model: model, showText: showText, showDisconnect: { model.cancelInput?(); confirmDisconnect = true })
        }
    }
    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            VStack(spacing:0) {
                if model.notice != nil { NoticeBanner(model:model).padding(.horizontal,10).padding(.bottom,6) }
                if landscape {
                    HStack(spacing:6) {
                        status.frame(width:44).padding(.vertical,22)
                        canvas.frame(maxWidth:.infinity,maxHeight:.infinity)
                        if model.keyboardVisible && !model.profile.viewOnly { VirtualKeyboard(model:model,showText:showText,compact:true).frame(width:min(380,geometry.size.width*0.45)) }
                        VStack(spacing:7) { Spacer(minLength:0); if model.profile.showNavigation { back; home; recent }; keyboard.disabled(model.profile.viewOnly); if phoneControls { phone; help }; settings; Spacer(minLength:0) }.padding(.vertical,8)
                    }.padding(.horizontal,5)
                } else {
                    canvas.frame(maxWidth:.infinity,maxHeight:.infinity)
                    if model.keyboardVisible && !model.profile.viewOnly { VirtualKeyboard(model:model,showText:showText).padding(.horizontal,4).padding(.top,4) }
                    ZStack {
                        HStack { status.frame(width:74); Spacer(); HStack(spacing:4) { keyboard.disabled(model.profile.viewOnly); if phoneControls { phone; help }; settings } }
                        if model.profile.showNavigation { HStack(spacing:4) { back; home; recent } }
                    }.frame(height:50).padding(.horizontal,6).padding(.top,3)
                }
            }
            .padding(.top,landscape ? 0 : max(0,24-geometry.safeAreaInsets.top))
            .onAppear { model.orientation(landscape) }
            .onChange(of:landscape) { model.orientation($0) }
        }.background(Color.black)
            .overlay {
                if confirmDisconnect {
                    ConfirmCard(title: L("断开连接？", "Disconnect?"),
                                message: L("确认结束当前远控会话。", "End this remote-control session?"),
                                actionTitle: L("确认断开", "Disconnect"),
                                cancel: { confirmDisconnect = false },
                                action: { confirmDisconnect = false; model.disconnect() })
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
        ("Phone screen", [("Phone button", "Mouse and keyboard control the phone's own screen"),
                          ("Push left off its edge, or tap the iPad", "Back to DeX"),
                          ("⌘ .   ⌘ [   ⌘ ⌫", "Back"), ("⌘ ↩", "Home"), ("⌥ Tab", "Recent apps")]),
        ("DeX", [("⌥ Tab", "Switch windows"), ("⌘ alone", "App drawer"),
                 ("Ctrl, ⌥, ⌘ shortcuts", "Passed to the app in DeX")]),
        ("Kept by iPadOS", [("⌘ H   ⌘ Tab   ⌘ Space", "Never reach the phone")]),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(sections, id: \.0) { title, rows in
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    ForEach(rows, id: \.0) { keys, action in
                        HStack(alignment: .top) { Text(keys).font(.system(.body, design: .monospaced)).frame(width: 190, alignment: .leading); Text(action).foregroundStyle(.secondary) }
                    }
                }
            }
        }.padding(20).frame(width: 480)
    }
}
