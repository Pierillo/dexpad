import SwiftUI
import GameController
import UniformTypeIdentifiers
import ScrcpyCore

enum ZoomCommand { case zoomIn, zoomOut, fit, actual }

// 画在黑边里的紧凑缩放条，对齐 Android ZoomSlider：竖条向上增大、横条向右增大，
// 带 fit 刻度与百分比气泡，拖动时回调 progress（0~1）。
final class ZoomSliderView: UIView {
    var vertical = true { didSet { if vertical != oldValue { setNeedsDisplay() } } }
    var progress: CGFloat = 0 { didSet { setNeedsDisplay() } }
    var fitProgress: CGFloat = -1 { didSet { setNeedsDisplay() } }
    var label = "" { didSet { setNeedsDisplay() } }
    var onChanged: ((CGFloat) -> Void)?
    private(set) var dragging = false

    private let trackColor = UIColor(white: 1, alpha: 0.35)
    private let activeColor = UIColor(red: 0.502, green: 0.886, blue: 0.765, alpha: 1)
    private let thumbColor = UIColor(red: 0.929, green: 0.961, blue: 0.969, alpha: 1)
    private let tickColor = UIColor(white: 1, alpha: 0.6)
    private let bubbleColor = UIColor(red: 0.051, green: 0.078, blue: 0.106, alpha: 0.9)
    private let textColor = UIColor(red: 0.929, green: 0.961, blue: 0.969, alpha: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = L("缩放滑块", "Zoom slider")
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var startX: CGFloat { 10 }
    private var endX: CGFloat { bounds.width - 10 }
    private var startY: CGFloat { 10 }
    private var endY: CGFloat { bounds.height - 10 }
    private func thumbX() -> CGFloat { vertical ? bounds.width / 2 : startX + (endX - startX) * progress }
    private func thumbY() -> CGFloat { vertical ? endY - (endY - startY) * progress : bounds.height / 2 }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: dragging = true; apply(pan.location(in: self)); onChanged?(progress)
        case .changed: apply(pan.location(in: self)); onChanged?(progress)
        case .ended, .cancelled, .failed: apply(pan.location(in: self)); dragging = false; onChanged?(progress)
        default: break
        }
    }
    private func apply(_ point: CGPoint) {
        let value: CGFloat
        if vertical {
            let range = endY - startY
            value = range <= 0 ? 0 : (endY - point.y) / range
        } else {
            let range = endX - startX
            value = range <= 0 ? 0 : (point.x - startX) / range
        }
        progress = max(0, min(1, value))
    }

    override func draw(_ rect: CGRect) {
        let ctx = UIGraphicsGetCurrentContext()
        let sx = startX, ex = endX, sy = startY, ey = endY
        func stroke(_ path: UIBezierPath, _ color: UIColor, _ width: CGFloat) {
            color.setStroke(); path.lineWidth = width; path.lineCapStyle = .round; path.stroke()
        }
        if vertical {
            stroke(path(from: CGPoint(x: bounds.width / 2, y: sy), to: CGPoint(x: bounds.width / 2, y: ey)), trackColor, 4)
            stroke(path(from: CGPoint(x: bounds.width / 2, y: thumbY()), to: CGPoint(x: bounds.width / 2, y: ey)), activeColor, 4)
            if fitProgress >= 0 {
                let ty = ey - (ey - sy) * fitProgress
                if ty > 0 { stroke(path(from: CGPoint(x: bounds.width / 2 - 7, y: ty), to: CGPoint(x: bounds.width / 2 + 7, y: ty)), tickColor, 2) }
            }
        } else {
            stroke(path(from: CGPoint(x: sx, y: bounds.height / 2), to: CGPoint(x: ex, y: bounds.height / 2)), trackColor, 4)
            stroke(path(from: CGPoint(x: sx, y: bounds.height / 2), to: CGPoint(x: thumbX(), y: bounds.height / 2)), activeColor, 4)
            if fitProgress >= 0 {
                let tx = sx + (ex - sx) * fitProgress
                if tx >= 0 { stroke(path(from: CGPoint(x: tx, y: bounds.height / 2 - 7), to: CGPoint(x: tx, y: bounds.height / 2 + 7)), tickColor, 2) }
            }
        }
        thumbColor.setFill()
        ctx?.fillEllipse(in: CGRect(x: thumbX() - 7, y: thumbY() - 7, width: 14, height: 14))
        guard !label.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10), .foregroundColor: textColor]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let width = textSize.width + 12, height: CGFloat = 18
        var left: CGFloat, top: CGFloat
        if vertical {
            left = (bounds.width - width) / 2
            top = thumbY() - height - 7
            if top < 0 { top = thumbY() + 7 }
        } else {
            left = thumbX() - width / 2
            left = max(0, min(bounds.width - width, left))
            top = (bounds.height - height) / 2 - 15
            if top < 0 { top = 1 }
        }
        top = max(0, min(bounds.height - height, top))
        let bubble = CGRect(x: left, y: top, width: width, height: height)
        bubbleColor.setFill()
        UIBezierPath(roundedRect: bubble, cornerRadius: height / 2).fill()
        (label as NSString).draw(at: CGPoint(x: bubble.midX - textSize.width / 2, y: bubble.midY - textSize.height / 2), withAttributes: attrs)
    }
    private func path(from a: CGPoint, to b: CGPoint) -> UIBezierPath {
        let p = UIBezierPath(); p.move(to: a); p.addLine(to: b); return p
    }
}

struct RemoteCanvas: UIViewRepresentable {
    @ObservedObject var model: AppModel
    func makeUIView(context: Context) -> CanvasView {
        let view = CanvasView(model: model)
        model.cancelInput = { [weak view] in view?.cancelAll() }
        model.togglePhoneInput = { [weak view] in view?.togglePhone() }
        model.autoEnterPhone = { [weak view] in view?.autoEnter() }
        model.zoomCommand = { [weak view] in view?.applyZoom($0) }
        return view
    }
    func updateUIView(_ view: CanvasView, context: Context) {
        view.width = model.videoWidth
        view.height = model.videoHeight
        view.surfaceAccessibility.accessibilityValue = "\(view.width)x\(view.height)"
        view.syncPeripherals()
        view.setNeedsLayout()
    }
    static func dismantleUIView(_ view: CanvasView, coordinator: ()) { view.teardown() }
}

final class CanvasView: UIView, UIKeyInput, UIPointerInteractionDelegate, UIGestureRecognizerDelegate, UIDropInteractionDelegate {
    private weak var model: AppModel?
    private let display: VideoRenderer
    private let zoomMap: ZoomMap
    lazy var surfaceAccessibility = UIAccessibilityElement(accessibilityContainer: self)
    private let zoomSlider = ZoomSliderView(frame: .zero)
    private let fitButton = UIButton(type: .system)
    var width: Int, height: Int
    private struct Finger { var id: UInt64; var start: CGPoint; var point: CGPoint; var edge: Int?; var sent = false; var handled = false }
    private var fingers: [ObjectIdentifier: Finger] = [:], nextID: UInt64 = 0
    private var activePencil: ObjectIdentifier?, lastPencilPoint: (x: Int, y: Int)?
    private var zoom: CGFloat = 1.0, pan: CGPoint = .zero
    private let emptyKeyboard = UIView(frame: .zero)
    // Mouse / trackpad (desktop mode): buttons held, 3-finger gesture state, and keyboard state.
    private var mouseButtons: UInt32 = 0, scrollRest = CGPoint.zero, resizeWork: DispatchWorkItem?, sentSize: [Int] = []
    private var threeFingerPan: UIPanGestureRecognizer?, threeFingerFired = false
    private var heldKeys: [Int: (code: UInt32, meta: UInt32)] = [:], repeatTimer: Timer?, repeatHID: Int?
    // DeX UHID boot keyboard state (supports native Android Spanish/international layout, dead keys, AltGr, ISO <>).
    private var dexUhidEnabled = false
    private var uhidModifiers: UInt8 = 0, uhidKeys: [UInt8] = [], remappedUhidKeys: [Int: UInt8] = [:], cmdChordUsed = false
    // Gamepad passthrough (GCController -> UHID gamepad).
    private weak var activeGamepad: GCController?
    private var gamepadEnabled = false
    // Phone mode: the mouse and keyboard drive the phone's own screen; push left off its left edge to come back.
    private static let exitPush: CGFloat = 160, gain: CGFloat = 2
    private var phoneDisplaySize: CGSize {
        let s = model?.display0Size ?? CGSize(width: 1440, height: 3120)
        return CGSize(width: max(320, min(s.width, s.height)), height: max(320, max(s.width, s.height)))
    }
    private var lastHover = CGPoint.zero, push: CGFloat = 0, phoneX: CGFloat = 0
    private var phoneButtons: UInt8 = 0, pending = CGPoint.zero, wheelRest: Float = 0, wasLocked = false
    private var phoneRetryWork: DispatchWorkItem?
    private static var lockPointer = false, patched: Set<ObjectIdentifier> = []
    private weak var lockedRoot: UIViewController?
    private var autoEnterWork: DispatchWorkItem?, savedMinimumSize: CGSize?
    private weak var sizedScene: UIWindowScene?
    private var observers: [NSObjectProtocol] = []
    private var phoneMode: Bool { model?.phoneMode == true }
    private var useDeXUhidKeyboard: Bool { desktop && !phoneMode && !inputOnly && model?.profile.viewOnly == false && model?.ready == true }
    override var inputView: UIView? { emptyKeyboard }
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    init(model: AppModel) {
        self.model = model
        display = model.renderer
        zoomMap = ZoomMap(video: model.renderer.overview)
        width = model.videoWidth
        height = model.videoHeight
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.addSublayer(display.layer)
        surfaceAccessibility.accessibilityIdentifier = "remoteSurface"
        surfaceAccessibility.accessibilityLabel = L("远控屏幕", "Remote screen")
        addSubview(zoomSlider)
        zoomSlider.onChanged = { [weak self] progress in self?.setZoomProgress(progress) }
        fitButton.setImage(UIImage(systemName:"arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize:18, weight:.medium)), for: .normal)
        fitButton.tintColor = UIColor(red:0.502,green:0.886,blue:0.765,alpha:1)
        fitButton.backgroundColor = UIColor(red:0.051,green:0.078,blue:0.106,alpha:0.6)
        fitButton.layer.cornerRadius = 20
        fitButton.addTarget(self, action: #selector(fitTapped), for: .touchUpInside)
        fitButton.accessibilityLabel = L("适应屏幕","Fit to screen")
        addSubview(fitButton)
        addSubview(zoomMap)
        accessibilityElements = [surfaceAccessibility, zoomSlider, fitButton, zoomMap]
        zoomMap.onPreviewVisible = { [weak display] visible in display?.setOverviewVisible(visible) }
        zoomMap.onLocate = { [weak self] point in self?.locateViewport(point) }
        zoomMap.onScale = { [weak self] factor in self?.scaleViewport(factor) }
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all; scroll.allowedTouchTypes = []; addGestureRecognizer(scroll)
        let threeFinger = UIPanGestureRecognizer(target: self, action: #selector(threeFingerSwiped(_:)))
        threeFinger.minimumNumberOfTouches = 3
        threeFinger.maximumNumberOfTouches = 3
        threeFinger.allowedScrollTypesMask = []
        threeFinger.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
            NSNumber(value: UITouch.TouchType.direct.rawValue)
        ]
        threeFinger.delegate = self
        addGestureRecognizer(threeFinger)
        threeFingerPan = threeFinger
        addInteraction(UIPointerInteraction(delegate: self))
        addInteraction(UIDropInteraction(delegate: self))
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCMouseDidBecomeCurrent, object: nil, queue: .main) { [weak self] note in (note.object as? GCMouse).map { self?.attach($0) } })
        // A mouse that disconnects mid-click never reports the release.
        observers.append(center.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] _ in if self?.phoneMode == true { self?.leavePhone() } })
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            if let controller = note.object as? GCController { self?.attachGamepad(controller) }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            if let controller = note.object as? GCController, self?.activeGamepad === controller { self?.detachGamepad() }
        })
        observers.append(center.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            // The system drops the lock on app switch or when the window stops being full screen.
            guard let self, let scene = self.window?.windowScene, note.object as? UIWindowScene === scene else { return }
            let locked = scene.pointerLockState?.isLocked == true
            if self.phoneMode && self.wasLocked && !locked { self.leavePhone() }
            self.wasLocked = locked
        })
        // Keyboard-and-mouse-only: the phone has the mouse and keyboard whenever DexPad is the focused app or window.
        for name in [UIWindow.didBecomeKeyNotification, UIScene.didActivateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let window = self.window, note.object as AnyObject === window || note.object as AnyObject === window.windowScene else { return }
                self.autoEnter()
            })
        }
        observers.append(center.addObserver(forName: UIWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            if let self, note.object as? UIWindow === self.window, self.phoneMode { self.leavePhone() }
        })
        GCMouse.current.map(attach)
        syncPeripherals()
    }
    func syncPeripherals() {
        ensureDeXUhidKeyboard()
        if !inputOnly && model?.ready == true && model?.profile.viewOnly == false {
            if activeGamepad == nil, let controller = GCController.controllers().first(where: { $0.extendedGamepad != nil }) {
                attachGamepad(controller)
            }
        } else if gamepadEnabled {
            detachGamepad()
        }
    }
    private func ensureDeXUhidKeyboard() {
        guard useDeXUhidKeyboard, !dexUhidEnabled else { return }
        dexUhidEnabled = true
        model?.setDeXUhidKeyboard(true)
    }
    private func attachGamepad(_ controller: GCController) {
        guard !inputOnly, model?.ready == true, model?.profile.viewOnly == false, let pad = controller.extendedGamepad else { return }
        if activeGamepad !== controller {
            activeGamepad?.extendedGamepad?.valueChangedHandler = nil
            activeGamepad = controller
        }
        if !gamepadEnabled {
            gamepadEnabled = true
            model?.setGamepad(true)
        }
        controller.handlerQueue = .main
        pad.valueChangedHandler = { [weak self] gamepad, _ in
            self?.sendGamepadState(gamepad)
        }
        sendGamepadState(pad)
    }
    private func detachGamepad() {
        activeGamepad?.extendedGamepad?.valueChangedHandler = nil
        activeGamepad = nil
        if gamepadEnabled {
            gamepadEnabled = false
            model?.setGamepad(false)
        }
    }
    private func sendGamepadState(_ pad: GCExtendedGamepad) {
        guard gamepadEnabled, !inputOnly, model?.ready == true, model?.profile.viewOnly == false else { return }
        var buttons: UInt16 = 0
        if pad.buttonA.isPressed { buttons |= (1 << 0) }
        if pad.buttonB.isPressed { buttons |= (1 << 1) }
        if pad.buttonX.isPressed { buttons |= (1 << 3) }
        if pad.buttonY.isPressed { buttons |= (1 << 4) }
        if pad.leftShoulder.isPressed { buttons |= (1 << 6) }
        if pad.rightShoulder.isPressed { buttons |= (1 << 7) }
        if pad.leftTrigger.isPressed { buttons |= (1 << 8) }
        if pad.rightTrigger.isPressed { buttons |= (1 << 9) }
        if pad.buttonOptions?.isPressed == true { buttons |= (1 << 10) }
        if pad.buttonMenu.isPressed { buttons |= (1 << 11) }
        if pad.buttonHome?.isPressed == true { buttons |= (1 << 12) }
        if pad.leftThumbstickButton?.isPressed == true { buttons |= (1 << 13) }
        if pad.rightThumbstickButton?.isPressed == true { buttons |= (1 << 14) }
        let up = pad.dpad.up.isPressed, down = pad.dpad.down.isPressed, left = pad.dpad.left.isPressed, right = pad.dpad.right.isPressed
        let hat: UInt8
        switch (up, right, down, left) {
        case (true, false, false, false): hat = 0
        case (true, true, false, false):  hat = 1
        case (false, true, false, false): hat = 2
        case (false, true, true, false):  hat = 3
        case (false, false, true, false): hat = 4
        case (false, false, true, true):  hat = 5
        case (false, false, false, true): hat = 6
        case (true, false, false, true):  hat = 7
        default:                          hat = 8
        }
        func axis(_ v: Float) -> Int16 { Int16(max(-32767, min(32767, Int((v * 32767).rounded())))) }
        func trigger(_ v: Float) -> UInt8 { UInt8(max(0, min(255, Int((v * 255).rounded())))) }
        let report = Control.uhidGamepadReport(
            buttons: buttons,
            hat: hat,
            lx: axis(pad.leftThumbstick.xAxis.value),
            ly: axis(-pad.leftThumbstick.yAxis.value),
            rx: axis(pad.rightThumbstick.xAxis.value),
            ry: axis(-pad.rightThumbstick.yAxis.value),
            l2: trigger(pad.leftTrigger.value),
            r2: trigger(pad.rightTrigger.value)
        )
        model?.sendGamepad(report: report)
    }
    private var inputOnly: Bool { model?.profile.inputOnly == true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Keyboard-and-mouse-only shows nothing but a status panel, so let Stage Manager shrink its window to the system minimum.
        guard inputOnly, let scene = window?.windowScene, let restrictions = scene.sizeRestrictions else { return }
        sizedScene = scene
        if savedMinimumSize == nil { savedMinimumSize = restrictions.minimumSize }
        restrictions.minimumSize = CGSize(width: 100, height: 100)
    }
    /// Also called when the session becomes ready.
    func autoEnter() {
        // ponytail: after the scene-phase change, which cancels input on .inactive; 0.2 s is a guess at "after".
        autoEnterWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            // Not behind a sheet, popover or full-screen cover (settings, text entry, help).
            guard let self, self.inputOnly, !self.phoneMode, let window = self.window, window.isKeyWindow,
                  window.windowScene?.activationState == .foregroundActive, window.rootViewController?.presentedViewController == nil else { return }
            self.enterPhone()
        }
        autoEnterWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    private func attach(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = { [weak self] _, dx, dy in self?.moved(CGFloat(dx) * Self.gain, CGFloat(-dy) * Self.gain) }  // GC deltas are y-up
        for (button, bit) in [(input.leftButton, UInt8(1)), (input.rightButton, 2), (input.middleButton, 4)] {
            button?.pressedChangedHandler = { [weak self] _, _, pressed in
                guard let self, self.phoneMode else { return }
                if pressed { self.phoneButtons |= bit } else { self.phoneButtons &= ~bit }
                self.model?.phoneMouse(buttons: self.phoneButtons, dx: 0, dy: 0)
            }
        }
        input.scroll.yAxis.valueChangedHandler = { [weak self] _, value in
            guard let self, self.phoneMode else { return }
            self.wheelRest += value; let notches = Int(self.wheelRest.rounded(.towardZero))
            if notches != 0 { self.wheelRest -= Float(notches); self.model?.phoneMouse(buttons: self.phoneButtons, dx: 0, dy: 0, wheel: notches) }
        }
    }
    private func moved(_ dx: CGFloat, _ dy: CGFloat) {
        guard phoneMode else { return }
        guard model?.phoneAvailable == true else { leavePhone(); return }
        phoneX = min(phoneDisplaySize.width, max(0, phoneX + dx))
        push = phoneX == 0 && dx < 0 ? push - dx : dx > 0 ? 0 : push
        if push > Self.exitPush && !inputOnly { leavePhone(); return }
        pending.x += dx; pending.y += dy
        let ix = Int(pending.x.rounded(.towardZero)), iy = Int(pending.y.rounded(.towardZero))
        guard ix != 0 || iy != 0 else { return }
        pending.x -= CGFloat(ix); pending.y -= CGFloat(iy)
        model?.phoneMouse(buttons: phoneButtons, dx: ix, dy: iy)
    }
    func togglePhone() { if phoneMode { leavePhone() } else { enterPhone() } }
    private func enterPhone(retrying: Bool = false) {
        guard desktop || inputOnly, model?.profile.viewOnly == false, model?.ready == true else { return }
        if model?.phoneAvailable != true {
            model?.ensurePhone()
            if !retrying {
                phoneRetryWork?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.enterPhone(retrying: true) }
                phoneRetryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            }
            return
        }
        phoneRetryWork?.cancel(); phoneRetryWork = nil
        cancelAll()
        // HOVER_EXIT so DeX stops drawing its cursor while the phone has the mouse; the next hover brings it back.
        if desktop, let p = remote(lastHover) { model?.mouseMove(10, x: p.x, y: p.y, actionButton: 0, buttons: 0) }
        model?.phoneMode = true; model?.phoneScreenOn(); model?.setPhoneKeyboard(true)
        becomeFirstResponder()  // keys only reach pressesBegan while the canvas is first responder
        push = 0; phoneX = 0; pending = .zero; phoneButtons = 0; wheelRest = 0; wasLocked = false
        // Start the phone cursor at its left edge, half way down. Separate reports: merged, the offset would clamp away.
        model?.phoneReport(Control.uhidMouse(buttons: 0, dx: -32767, dy: -32767))
        model?.phoneReport(Control.uhidMouse(buttons: 0, dx: 0, dy: Int(phoneDisplaySize.height / 2)))
        setPointerLock(true)
    }
    private func leavePhone() {
        phoneRetryWork?.cancel(); phoneRetryWork = nil
        releaseKeys()  // still routed to the phone
        if phoneButtons != 0 { phoneButtons = 0; model?.phoneMouse(buttons: 0, dx: 0, dy: 0) }
        model?.setPhoneKeyboard(false); model?.phoneMode = false; push = 0; wasLocked = false
        setPointerLock(false)
    }
    /// SwiftUI has no pointer-lock modifier, so give the root hosting controller's own class a prefersPointerLocked, once.
    private func setPointerLock(_ on: Bool) {
        if !on { Self.lockPointer = false }
        // Unlocking also runs from teardown, when the canvas has already left its window.
        guard let root = on ? window?.rootViewController : lockedRoot ?? window?.rootViewController else { return }
        Self.lockPointer = on
        lockedRoot = on ? root : nil
        let cls: AnyClass = type(of: root), selector = #selector(getter: UIViewController.prefersPointerLocked)
        if Self.patched.insert(ObjectIdentifier(cls)).inserted, let method = class_getInstanceMethod(UIViewController.self, selector) {
            let block: @convention(block) (AnyObject) -> Bool = { _ in CanvasView.lockPointer }
            class_replaceMethod(cls, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
        }
        root.setNeedsUpdateOfPrefersPointerLocked()
    }
    private var desktop: Bool { model?.profile.desktop == true }
    // DeX draws its own cursor over the video rect; keep the iPad cursor visible over letterbox bars and controls.
    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard desktop && !inputOnly && displayedRect.contains(request.location) else { return nil }
        return UIPointerRegion(rect: displayedRect, identifier: "video" as NSString)
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        desktop && !inputOnly && (region.identifier as? String) == "video" ? .hidden() : nil
    }
    private func remote(_ p: CGPoint) -> (x: Int, y: Int)? {
        let frame = displayedRect; guard frame.width > 0 && frame.height > 0 else { return nil }
        return (min(width - 1, max(0, Int((p.x - frame.minX) * CGFloat(width) / frame.width))), min(height - 1, max(0, Int((p.y - frame.minY) * CGFloat(height) / frame.height))))
    }
    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        guard !phoneMode else { return }
        let loc = hover.location(in: self)
        if hover.state == .ended || hover.state == .cancelled {
            if let p = remote(lastHover) { model?.mouseMove(10, x: p.x, y: p.y, actionButton: 0, buttons: 0) }
            return
        }
        lastHover = loc
        guard mouseButtons == 0, activePencil == nil, [.began, .changed].contains(hover.state), let p = remote(loc) else { return }
        model?.mouseMove(7, x: p.x, y: p.y, actionButton: 0, buttons: 0)
    }
    @objc private func scrolled(_ pan: UIPanGestureRecognizer) {
        let ended = pan.state == .ended || pan.state == .cancelled || pan.state == .failed
        guard !phoneMode else { if ended { scrollRest = .zero }; return }
        if (uhidModifiers & 0x88) != 0 { cmdChordUsed = true }
        // ~30 pt of trackpad travel per wheel notch; keep the remainder so slow scrolls still move.
        let t = pan.translation(in: self); pan.setTranslation(.zero, in: self)
        let speed = CGFloat(model?.scrollSpeed ?? 1.0)
        let sign: CGFloat = (model?.naturalScroll ?? true) ? 1.0 : -1.0
        scrollRest.x += (t.x / 30) * speed * sign
        scrollRest.y += (t.y / 30) * speed * sign
        let h = (scrollRest.x * 16).rounded(.towardZero) / 16, v = (scrollRest.y * 16).rounded(.towardZero) / 16
        if ended { scrollRest = .zero }
        guard (h != 0 || v != 0), let p = remote(pan.location(in: self)) else { return }
        if !ended { scrollRest.x -= h; scrollRest.y -= v }
        model?.scroll(x: p.x, y: p.y, h: Double(-h), v: Double(v), buttons: mouseButtons)
    }
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === threeFingerPan {
            return desktop && !phoneMode && !inputOnly && activePencil == nil && model?.profile.viewOnly == false
        }
        return true
    }
    @objc private func threeFingerSwiped(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            threeFingerFired = false
            releaseFingers()
        case .changed:
            guard !threeFingerFired else { return }
            let t = pan.translation(in: self)
            guard hypot(t.x, t.y) >= 48 else { return }
            threeFingerFired = true
            releaseFingers()
            if abs(t.y) >= abs(t.x) {
                model?.key(t.y < 0 ? 187 : 3)  // Up: DeX Recents / Mission Control; Down: Home / show desktop
            } else {
                // Left: Alt+Tab; Right: Alt+Shift+Tab
                model?.key(61, meta: t.x < 0 ? 0x12 : (0x12 | 0x41))
            }
        case .ended, .cancelled, .failed:
            threeFingerFired = false
        default: break
        }
    }
    /// Sends a press or release per changed button, else a move. Returns the touches that are not mouse.
    private func mouse(_ touches: Set<UITouch>, _ event: UIEvent?, ended: Bool = false) -> Set<UITouch> {
        let pointer = touches.filter { $0.type == .indirectPointer }
        if phoneMode { return touches.subtracting(pointer) }  // GCMouse handles buttons on the phone
        guard let touch = pointer.first, let p = remote(touch.location(in: self)) else { return touches.subtracting(pointer) }
        if (uhidModifiers & 0x88) != 0 { cmdChordUsed = true }
        let now = ended ? 0 : UInt32(event?.buttonMask.rawValue ?? 1) & 7, old = mouseButtons
        for bit in [UInt32(1), 2, 4] where (now ^ old) & bit != 0 {
            mouseButtons ^= bit
            model?.mouse(now & bit != 0 ? 0 : 1, x: p.x, y: p.y, actionButton: bit, buttons: mouseButtons)
        }
        if now == old && now != 0 { model?.mouseMove(2, x: p.x, y: p.y, actionButton: 0, buttons: now) }
        return touches.subtracting(pointer)
    }
    private func releaseMouse() { if mouseButtons != 0 { for bit in [UInt32(1), 2, 4] where mouseButtons & bit != 0 { mouseButtons ^= bit; model?.mouse(1, x: 0, y: 0, actionButton: bit, buttons: mouseButtons) } } }
    // Drag & Drop files (iPad -> S25 Ultra /sdcard/Download/).
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        model?.ready == true && model?.profile.viewOnly == false && !inputOnly && !session.items.isEmpty
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        for item in session.items {
            let provider = item.itemProvider
            guard let typeId = provider.registeredTypeIdentifiers.first else { continue }
            let suggested = provider.suggestedName
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { [weak self] url, _ in
                if let url, let data = try? Data(contentsOf: url) {
                    let ext = !url.pathExtension.isEmpty ? url.pathExtension : (UTType(typeId)?.preferredFilenameExtension ?? "")
                    let name = Self.dropFilename(suggested: suggested, fallback: url.lastPathComponent, ext: ext)
                    Task { @MainActor [weak self] in self?.model?.sendFileData(filename: name, data: data) }
                    return
                }
                provider.loadDataRepresentation(forTypeIdentifier: typeId) { [weak self] data, _ in
                    guard let data else { return }
                    let ext = UTType(typeId)?.preferredFilenameExtension ?? "bin"
                    let name = Self.dropFilename(suggested: suggested, fallback: "dropped-file", ext: ext)
                    Task { @MainActor [weak self] in self?.model?.sendFileData(filename: name, data: data) }
                }
            }
        }
    }
    private static func dropFilename(suggested: String?, fallback: String, ext: String) -> String {
        let base = (suggested?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        if !(base as NSString).pathExtension.isEmpty || ext.isEmpty { return base }
        return "\(base).\(ext)"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        // Ask for a DeX display matching the canvas once the session is live (earlier sends are dropped).
        // Debounced so a rotation or Stage Manager drag sends one resize; multiples of 8 suit the encoder.
        let want = [Int(bounds.width * nativePixelScale) / 8 * 8, Int(bounds.height * nativePixelScale) / 8 * 8]
        if desktop && model?.ready == true && want[0] > 0 && want[1] > 0 {
            if model?.keyboardVisible == true {
                resizeWork?.cancel(); resizeWork = nil
            } else if want == [width, height] {
                resizeWork?.cancel(); resizeWork = nil; sentSize = want
            } else if want != sentSize {
                sentSize = want; resizeWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.model?.keyboardVisible != true else { return }
                    self.model?.resizeDisplay(width: want[0], height: want[1])
                }
                resizeWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
            }
        }
        pan = clampPan(pan)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.layer.frame = displayedRect
        CATransaction.commit()
        surfaceAccessibility.accessibilityFrameInContainerSpace = bounds
        updateZoomSlider()
        updateZoomLabel()
        zoomMap.frame = bounds
        zoomMap.update(content: displayedRect, source: CGSize(width: width, height: height),
                       enabled: model?.ready == true && model?.pipActive == false)
    }

    func teardown() {
        resizeWork?.cancel(); resizeWork = nil
        phoneRetryWork?.cancel(); phoneRetryWork = nil
        autoEnterWork?.cancel(); autoEnterWork = nil
        repeatTimer?.invalidate(); repeatTimer = nil; repeatHID = nil
        let ownsSession = model?.renderer === display
        if ownsSession {
            cancelAll()
            detachGamepad()
            if dexUhidEnabled { dexUhidEnabled = false; model?.setDeXUhidKeyboard(false) }
        } else {
            activeGamepad = nil
            gamepadEnabled = false
            dexUhidEnabled = false
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let size = savedMinimumSize { sizedScene?.sizeRestrictions?.minimumSize = size }  // window is gone by teardown
        display.setOverviewVisible(false)
    }

    private func locateViewport(_ point: CGPoint) {
        cancelAll()
        pan = clampPan(CGPoint(x: (0.5 - point.x) * displayedRect.width,
                               y: (0.5 - point.y) * displayedRect.height))
        setNeedsLayout()
    }

    private func scaleViewport(_ factor: CGFloat) {
        cancelAll()
        let next = max(1, min(maxZoom, zoom * factor))
        pan = CGPoint(x: pan.x * next / zoom, y: pan.y * next / zoom)
        zoom = next
        pan = clampPan(pan)
        setNeedsLayout()
    }
    // 适应屏幕（fit）时一个远端像素对应的本机点数。
    private var isNearNativeFit: Bool {
        desktop && width > 0 && height > 0 &&
        abs(bounds.width * nativePixelScale - CGFloat(width)) <= 8 &&
        abs(bounds.height * nativePixelScale - CGFloat(height)) <= 8
    }
    private var fitScale: CGFloat {
        if isNearNativeFit { return 1 / nativePixelScale }
        return min(bounds.width / CGFloat(max(width, 1)), bounds.height / CGFloat(max(height, 1)))
    }
    private var nativePixelScale: CGFloat {
        let s = window?.screen ?? UIScreen.main
        let boundsLong = max(s.bounds.width, s.bounds.height)
        let nativeLong = max(s.nativeBounds.width, s.nativeBounds.height)
        return boundsLong > 0 ? nativeLong / boundsLong : s.nativeScale
    }
    private var denom: CGFloat { fitScale * nativePixelScale }
    private var minZoom: CGFloat { denom > 0 ? min(1, 1 / denom) : 1 }
    private var maxZoom: CGFloat { max(6, denom > 0 ? 1 / denom : 6) } // 100% 可能高于 6 倍，放大不能反向缩小
    private func zoomProgress(_ z: CGFloat) -> CGFloat { let low = minZoom, high = maxZoom; return high <= low ? 0 : max(0, min(1, (z - low) / (high - low))) }
    private func progressZoom(_ p: CGFloat) -> CGFloat { let low = minZoom, high = maxZoom; return low + (high - low) * max(0, min(1, p)) }
    private var fitRect: CGRect {
        if isNearNativeFit {
            let w = CGFloat(width) / nativePixelScale, h = CGFloat(height) / nativePixelScale
            return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        }
        let s = fitScale
        return CGRect(x: (bounds.width - CGFloat(width) * s) / 2, y: (bounds.height - CGFloat(height) * s) / 2, width: CGFloat(width) * s, height: CGFloat(height) * s)
    }
    // 缩放与平移后的实际显示矩形：层 frame 与触摸映射共用，保证画面和坐标一致。
    private var displayedRect: CGRect {
        let base = fitRect
        let scaled = CGRect(x: base.midX - base.width * zoom / 2, y: base.midY - base.height * zoom / 2, width: base.width * zoom, height: base.height * zoom)
        return scaled.offsetBy(dx: pan.x, dy: pan.y)
    }
    private func clampPan(_ p: CGPoint) -> CGPoint {
        let base = fitRect, w = base.width * zoom, h = base.height * zoom
        let maxX = max(0, (w - bounds.width) / 2), maxY = max(0, (h - bounds.height) / 2)
        return CGPoint(x: min(maxX, max(-maxX, p.x)), y: min(maxY, max(-maxY, p.y)))
    }
    func applyZoom(_ command: ZoomCommand) {
        cancelAll() // 缩放前释放已有触点，避免坐标映射改变后残留触点误触远端
        switch command {
        case .fit: zoom = 1; pan = .zero
        case .actual: zoom = denom > 0 ? 1 / denom : 1; pan = .zero
        case .zoomIn: zoom = min(maxZoom, zoom * 1.25)
        case .zoomOut: zoom = max(minZoom, zoom / 1.25)
        }
        pan = clampPan(pan); setNeedsLayout(); updateZoomLabel()
    }
    func setZoomProgress(_ p: CGFloat) {
        cancelAll()
        zoom = progressZoom(p)
        pan = clampPan(pan); setNeedsLayout(); updateZoomLabel()
    }
    @objc private func fitTapped() { applyZoom(.fit) }
    private func updateZoomLabel() {
        guard fitScale > 0 else { return }
        let percent = Int((fitScale * nativePixelScale * zoom * 100).rounded())
        if percent != model?.zoomPercent { model?.zoomPercent = percent }
    }
    private func updateZoomSlider() {
        guard width > 0, height > 0, !inputOnly else { zoomSlider.isHidden = true; fitButton.isHidden = true; return }
        let content = displayedRect
        let left = content.minX, right = bounds.width - content.maxX, top = content.minY, bottom = bounds.height - content.maxY
        let vertical = max(left, right) >= 60
        let horizontal = !vertical && max(top, bottom) >= 62
        guard vertical || horizontal else { zoomSlider.isHidden = true; fitButton.isHidden = true; return }
        // 拖动中保持滑块在手指下，不重定位以免打断手势
        if zoomSlider.dragging { return }
        zoomSlider.vertical = vertical
        zoomSlider.isHidden = false
        let w: CGFloat, h: CGFloat, cx: CGFloat, cy: CGFloat
        if vertical {
            w = 56; h = max(150, min(bounds.height - 170, 280))
            cx = left >= right - 8 ? left / 2 : bounds.width - right / 2 // 优先左黑边，右缘留给托盘把手
            cy = bounds.height / 2
        } else {
            h = 56; w = max(150, min(bounds.width - 160, 320))
            cx = bounds.width / 2
            cy = bottom >= top - 8 ? bounds.height - bottom / 2 : top / 2
        }
        zoomSlider.frame = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        zoomSlider.fitProgress = zoomProgress(1)
        zoomSlider.progress = zoomProgress(zoom)
        // 适应屏幕按钮：随缩放条一起显示，放在其一端
        let fw: CGFloat = 40, fh: CGFloat = 40
        var fx: CGFloat, fy: CGFloat
        if vertical {
            fx = cx - fw / 2
            fy = cy - h / 2 - fh - 8
            if fy < 4 { fy = cy + h / 2 + 8 }
        } else {
            fx = cx - w / 2 - fw - 8
            if fx < 4 { fx = cx + w / 2 + 8 }
            fy = cy - fh / 2
        }
        fx = max(4, min(bounds.width - fw - 4, fx))
        fy = max(4, min(bounds.height - fh - 4, fy))
        fitButton.frame = CGRect(x: fx, y: fy, width: fw, height: fh)
        fitButton.isHidden = false
    }
    private func emit(_ action: UInt8, _ finger: Finger, point: CGPoint? = nil) {
        let p = point ?? finger.point, frame = displayedRect; guard frame.width > 0 && frame.height > 0 else { return }
        let x = min(width - 1, max(0, Int((p.x - frame.minX) * CGFloat(width) / frame.width)))
        let y = min(height - 1, max(0, Int((p.y - frame.minY) * CGFloat(height) / frame.height)))
        model?.touch(action, pointer: finger.id, x: x, y: y, pressure: action == 1 ? 0 : 1)
    }
    private func edge(_ point: CGPoint) -> Int? {
        let frame = displayedRect
        let distances = [abs(point.x-frame.minX),abs(point.x-frame.maxX),abs(point.y-frame.maxY),abs(point.y-frame.minY)]
        let candidates = [point.x <= frame.minX+28, point.x >= frame.maxX-28, point.y >= frame.maxY-28, point.y <= frame.minY+28]
        return (0..<4).filter { candidates[$0] }.min { distances[$0] < distances[$1] }
    }
    private func pencilPressure(_ touch: UITouch, ended: Bool) -> Double {
        if ended { return 0 }
        guard touch.maximumPossibleForce > 0 else { return 1.0 }
        return min(1.0, max(0.05, Double(touch.force / touch.maximumPossibleForce)))
    }
    private func releaseFingers() {
        let active = fingers.values; fingers.removeAll()
        for finger in active where finger.sent && !finger.handled { emit(1, finger) }
    }
    private func releasePencil() {
        guard activePencil != nil else { return }
        activePencil = nil
        if let p = lastPencilPoint { model?.stylus(1, x: p.x, y: p.y, pressure: 0, buttons: 0) }
        lastPencilPoint = nil
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        becomeFirstResponder()
        if inputOnly {  // nothing to touch here; a click hands the mouse back to the phone
            if !phoneMode && touches.contains(where: { $0.type == .indirectPointer }) { enterPhone() }
            return
        }
        var remaining = mouse(touches, event); guard !remaining.isEmpty else { return }
        if phoneMode { leavePhone() }  // touching the iPad brings input back to DeX
        let content = displayedRect
        let pencils = remaining.filter { $0.type == .pencil }
        if let pencil = pencils.first {
            releaseFingers()
            activePencil = ObjectIdentifier(pencil)
            let loc = pencil.location(in: self)
            if content.contains(loc), let p = remote(loc) {
                zoomMap.remoteTouchBegan()
                lastPencilPoint = p
                model?.stylus(0, x: p.x, y: p.y, pressure: pencilPressure(pencil, ended: false), buttons: 0)
            }
            remaining = remaining.subtracting(pencils)
        }
        // Palm rejection: ignore direct finger touches while an Apple Pencil stroke is active.
        guard activePencil == nil, !remaining.isEmpty else { return }
        if remaining.contains(where: { content.contains($0.location(in: self)) }) {
            zoomMap.remoteTouchBegan()
        }
        for touch in remaining {
            let point = touch.location(in: self); var finger = Finger(id: nextID, start: point, point: point, edge: desktop ? nil : edge(point)); nextID &+= 1
            if !fingers.isEmpty {
                for (id, var other) in fingers where !other.handled {
                    if !other.sent && displayedRect.contains(other.start) {
                        emit(0, other, point: other.start)
                        other.sent = true
                    }
                    other.edge = nil
                    fingers[id] = other
                }
                finger.edge = nil
            }
            if finger.edge == nil && displayedRect.contains(point) { emit(0,finger); finger.sent = true }
            fingers[ObjectIdentifier(touch)] = finger
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var remaining = mouse(touches, event)
        if let pencilId = activePencil, let pencil = remaining.first(where: { ObjectIdentifier($0) == pencilId }) {
            if let p = remote(pencil.location(in: self)) {
                lastPencilPoint = p
                model?.stylus(2, x: p.x, y: p.y, pressure: pencilPressure(pencil, ended: false), buttons: 0)
            }
            remaining.remove(pencil)
        }
        guard activePencil == nil else { return }
        for touch in remaining {
            let id = ObjectIdentifier(touch); guard var finger = fingers[id] else { continue }; finger.point = touch.location(in: self)
            if !finger.handled {
                if let edge = finger.edge {
                    let dx = finger.point.x - finger.start.x, dy = finger.point.y - finger.start.y, frame = displayedRect
                    let inward = [dx, -dx, -dy, dy][edge], cross = edge < 2 ? abs(dy) : abs(dx)
                    let crossed = [finger.point.x >= frame.minX+10, finger.point.x <= frame.maxX-10, finger.point.y <= frame.maxY-10, finger.point.y >= frame.minY+10][edge]
                    if inward >= 22 && inward > cross * 1.15 && crossed {
                        if finger.sent { emit(1,finger) }; finger.handled = true; model?.navigate(edge)
                    } else if hypot(dx,dy) > 14 && (inward < 0 || cross > max(inward,1) * 1.5) {
                        finger.edge = nil
                        if displayedRect.contains(finger.start) { emit(0,finger,point:finger.start); finger.sent = true }
                    }
                }
                if finger.sent && !finger.handled { emit(2,finger) }
            }
            fingers[id] = finger
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        var remaining = mouse(touches, event, ended: true)
        if let pencilId = activePencil, let pencil = remaining.first(where: { ObjectIdentifier($0) == pencilId }) {
            activePencil = nil
            if let p = remote(pencil.location(in: self)) ?? lastPencilPoint {
                model?.stylus(1, x: p.x, y: p.y, pressure: 0, buttons: 0)
            }
            lastPencilPoint = nil
            remaining.remove(pencil)
        }
        for touch in remaining {
            let id = ObjectIdentifier(touch)
            guard var finger = fingers.removeValue(forKey: id) else { continue }
            if finger.handled { continue }
            finger.point = touch.location(in: self)
            if !finger.sent && displayedRect.contains(finger.start) { emit(0,finger,point:finger.start); finger.sent = true }
            if finger.sent { emit(1,finger) }
        }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelAll() }
    // iPadOS swallows key-ups when it takes focus (Cmd-Tab, Spotlight, sheets), so drop held keys then.
    override func resignFirstResponder() -> Bool { cancelAll(); return super.resignFirstResponder() }
    func cancelAll() {
        autoEnterWork?.cancel()
        phoneRetryWork?.cancel(); phoneRetryWork = nil
        if phoneMode { leavePhone() }
        releaseMouse(); releaseKeys(); releasePencil(); releaseFingers()
    }
    func insertText(_ text: String) { for char in text { if let stroke = KeyStroke.character(char) { model?.key(stroke.code,meta:stroke.meta) } else { model?.text(String(char)) } } }
    func deleteBackward() { model?.key(67) }
    private static func androidKey(_ hid: Int) -> UInt32? {
        if (4...29).contains(hid) { return UInt32(29+hid-4) }
        if (30...38).contains(hid) { return UInt32(8+hid-30) }
        if (58...69).contains(hid) { return UInt32(131+hid-58) }
        // HID 224-231: L/R Ctrl, Shift, Alt, GUI -> KEYCODE_CTRL/SHIFT/ALT/META_LEFT/RIGHT; 57 Caps Lock; 73 Insert; 100 ISO <>
        return [39:7,40:66,41:111,42:67,43:61,44:62,45:69,46:70,47:71,48:72,49:73,51:74,52:75,53:68,54:55,55:56,56:76,57:115,73:124,74:122,75:92,76:112,77:123,78:93,79:22,80:21,81:20,82:19,100:73,
                224:113,225:59,226:57,227:117,228:114,229:60,230:58,231:118][hid].map(UInt32.init)
    }
    private func meta(_ flags: UIKeyModifierFlags) -> UInt32 {
        var meta: UInt32 = 0
        if flags.contains(.control) { meta |= 0x3000 }
        if flags.contains(.alternate) { meta |= heldKeys[230] != nil ? 0x22 : 0x12 }
        if flags.contains(.shift) { meta |= 0x41 }
        if flags.contains(.command) { meta |= 0x30000 }
        if flags.contains(.alphaShift) { meta |= 0x100000 }
        return meta
    }
    private static func hidModifierBit(_ hid: Int) -> UInt8? {
        guard (224...231).contains(hid) else { return nil }
        return UInt8(1 << (hid - 224))
    }
    private func syncUhidModifierFlags(_ flags: UIKeyModifierFlags) {
        // Reconcile against UIKey.modifierFlags without losing Left vs Right (e.g. AltGr 0x40) distinction.
        if flags.contains(.control) { if (uhidModifiers & 0x11) == 0 { uhidModifiers |= 0x01 } } else { uhidModifiers &= ~0x11 }
        if flags.contains(.shift)   { if (uhidModifiers & 0x22) == 0 { uhidModifiers |= 0x02 } } else { uhidModifiers &= ~0x22 }
        if flags.contains(.alternate) { if (uhidModifiers & 0x44) == 0 { uhidModifiers |= 0x04 } } else { uhidModifiers &= ~0x44 }
        if flags.contains(.command) { if (uhidModifiers & 0x88) == 0 { uhidModifiers |= 0x08 } } else { uhidModifiers &= ~0x88 }
    }
    private func effectiveUhidModifiers(stripCmd: Bool = false) -> UInt8 {
        guard model?.mapCmdToCtrl == true else { return uhidModifiers }
        var mods = uhidModifiers
        let leftCmd = (mods & 0x08) != 0, rightCmd = (mods & 0x80) != 0
        mods &= ~0x88
        if !stripCmd {
            if leftCmd { mods |= 0x01 }
            if rightCmd { mods |= 0x10 }
        }
        return mods
    }
    private func handleUhidPressBegan(_ key: UIKey) -> Bool {
        let hid = Int(key.keyCode.rawValue)
        if let bit = Self.hidModifierBit(hid) {
            ensureDeXUhidKeyboard()
            let wasCmdHeld = (uhidModifiers & 0x88) != 0
            uhidModifiers |= bit
            if (bit & 0x88) != 0 && !wasCmdHeld { cmdChordUsed = false }
            model?.sendUhidKeyboard(modifiers: effectiveUhidModifiers(), keys: uhidKeys)
            return true
        }
        guard (4...101).contains(hid) else { return false }
        ensureDeXUhidKeyboard()
        syncUhidModifierFlags(key.modifierFlags)
        let cmdHeld = (uhidModifiers & 0x88) != 0
        let mapCmd = model?.mapCmdToCtrl == true
        var usage = UInt8(hid)
        var stripCmd = false
        let ctrlHeld = (uhidModifiers & 0x11) != 0
        if cmdHeld {
            cmdChordUsed = true
            if mapCmd && hid == 55 {
                // Cmd + . -> Esc (for keyboards without a physical Esc key)
                usage = 41
                stripCmd = true
            }
        }
        if hid == 25 && (uhidModifiers & 0x44) == 0 && ((cmdHeld && mapCmd) || ctrlHeld) {
            // Cmd+V (when mapped) or Ctrl+V -> push iPad clipboard before Ctrl+V lands on Android
            model?.syncLocalClipboardToRemote(paste: false)
        }
        remappedUhidKeys[hid] = usage
        if !uhidKeys.contains(usage) { uhidKeys.append(usage) }
        model?.sendUhidKeyboard(modifiers: effectiveUhidModifiers(stripCmd: stripCmd), keys: uhidKeys)
        return true
    }
    private func handleUhidPressEnded(_ key: UIKey) -> Bool {
        let hid = Int(key.keyCode.rawValue)
        if let bit = Self.hidModifierBit(hid) {
            guard dexUhidEnabled else { return false }
            let wasCmd = (bit & 0x88) != 0 && (uhidModifiers & bit) != 0
            uhidModifiers &= ~bit
            let mods = effectiveUhidModifiers()
            model?.sendUhidKeyboard(modifiers: mods, keys: uhidKeys)
            // Bare Cmd tap (no chord key/click/scroll pressed while Cmd was down) -> send Meta tap to open DeX app drawer.
            if wasCmd && model?.mapCmdToCtrl == true && !cmdChordUsed && uhidKeys.isEmpty && (uhidModifiers & 0x88) == 0 {
                model?.sendUhidKeyboard(modifiers: bit, keys: [])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self, self.dexUhidEnabled else { return }
                    self.model?.sendUhidKeyboard(modifiers: self.effectiveUhidModifiers(), keys: self.uhidKeys)
                }
            }
            if (uhidModifiers & 0x88) == 0 { cmdChordUsed = false }
            return true
        }
        guard let usage = remappedUhidKeys.removeValue(forKey: hid) else { return false }
        uhidKeys.removeAll { $0 == usage }
        model?.sendUhidKeyboard(modifiers: effectiveUhidModifiers(), keys: uhidKeys)
        return true
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if useDeXUhidKeyboard && handleUhidPressBegan(key) {
                handled = true
                continue
            }
            let hid = Int(key.keyCode.rawValue)
            guard let code = Self.androidKey(hid) else { continue }
            let meta = self.meta(key.modifierFlags)
            // iPadOS keeps Cmd-H for itself and the Folio has no Esc, so on the phone: Cmd-. / Cmd-[ / Cmd-Delete (or Esc)
            // is Back and Cmd-Return is Home. Alt-Tab (Recents) passes through as is.
            if phoneMode, let action = hid == 41 ? 4 : meta & 0x30000 == 0 ? nil : [55: 4, 47: 4, 42: 4, 40: 3][hid] {
                model?.key(UInt32(action)); handled = true; continue
            }
            if desktop || phoneMode {
                // Real down/up so Android sees held modifiers (Alt+Tab, Ctrl+drag) and a bare Cmd opens the app drawer.
                model?.keyEvent(0, code: code, meta: meta); heldKeys[hid] = (code, meta)
                if !(224...231).contains(hid) && hid != 57 { startRepeat(hid) }
            } else if !(224...231).contains(hid) && hid != 57 { model?.key(code,meta:meta) }  // mirror mode: modifiers ride in meta only
            handled = true
        }
        if !handled { super.pressesBegan(presses,with:event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if useDeXUhidKeyboard && dexUhidEnabled && handleUhidPressEnded(key) {
                handled = true
                continue
            }
            let hid = Int(key.keyCode.rawValue)
            guard let held = heldKeys.removeValue(forKey: hid) else { continue }
            if hid == repeatHID { repeatTimer?.invalidate(); repeatTimer = nil; repeatHID = nil }
            model?.keyEvent(1, code: held.code, meta: self.meta(key.modifierFlags)); handled = true
        }
        if heldKeys.isEmpty { repeatTimer?.invalidate(); repeatTimer = nil; repeatHID = nil }
        if !handled { super.pressesEnded(presses,with:event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { releaseKeys(); super.pressesCancelled(presses,with:event) }
    private func startRepeat(_ hid: Int) {
        // Injected key-downs never auto-repeat on Android, so resend the held key like a physical keyboard would.
        repeatTimer?.invalidate(); repeatHID = hid; var count: UInt32 = 0
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.repeatHID == hid, self.heldKeys[hid] != nil else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        guard let self, self.repeatHID == hid, let held = self.heldKeys[hid] else { timer.invalidate(); return }
                        count += 1; self.model?.keyEvent(0, code: held.code, meta: held.meta, repeat: count)
                    }
                }
            }
        }
    }
    private func releaseKeys() {
        repeatTimer?.invalidate(); repeatTimer = nil; repeatHID = nil
        if dexUhidEnabled && (uhidModifiers != 0 || !uhidKeys.isEmpty) {
            uhidModifiers = 0; uhidKeys.removeAll(); remappedUhidKeys.removeAll(); cmdChordUsed = false
            model?.sendUhidKeyboard(modifiers: 0, keys: [])
        } else {
            uhidModifiers = 0; uhidKeys.removeAll(); remappedUhidKeys.removeAll(); cmdChordUsed = false
        }
        // Release ordinary keys before modifiers, like a real keyboard.
        let modifier: (Int) -> Bool = { (224...231).contains($0) || $0 == 57 }
        for held in heldKeys.sorted(by: { !modifier($0.key) && modifier($1.key) }).map(\.value) { model?.keyEvent(1, code: held.code, meta: 0) }
        heldKeys.removeAll()
    }
}
