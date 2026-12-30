import Foundation

public enum ScrcpyError: Error, LocalizedError, Equatable {
    case message(String)
    case connectionRefused(host: String, port: Int)
    public var isConnectionRefused: Bool {
        if case .connectionRefused = self { return true }
        return false
    }
    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .connectionRefused(let host, let port):
            return "Connection refused by \(host):\(port) — Wireless Debugging port may have changed"
        }
    }
}

extension Data {
    public func uint16BE(_ offset: Int = 0) -> UInt16 { UInt16(self[startIndex + offset]) << 8 | UInt16(self[startIndex + offset + 1]) }
    public func uint32LE(_ offset: Int = 0) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(self[startIndex + offset + $1]) << (8 * $1) } }
    public func uint32BE(_ offset: Int = 0) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(self[startIndex + offset + $1]) } }
    public func uint64BE(_ offset: Int = 0) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(self[startIndex + offset + $1]) } }
    public mutating func appendLE(_ value: UInt32) { for i in 0..<4 { append(UInt8(truncatingIfNeeded: value >> (i * 8))) } }
    public mutating func appendUInt16LE(_ value: UInt16) { append(UInt8(truncatingIfNeeded: value)); append(UInt8(truncatingIfNeeded: value >> 8)) }
    public mutating func appendBE(_ value: UInt32) { for i in (0..<4).reversed() { append(UInt8(truncatingIfNeeded: value >> (i * 8))) } }
    public mutating func appendBE(_ value: UInt16) { append(UInt8(truncatingIfNeeded: value >> 8)); append(UInt8(truncatingIfNeeded: value)) }
    public mutating func appendBE(_ value: UInt64) { for i in (0..<8).reversed() { append(UInt8(truncatingIfNeeded: value >> (i * 8))) } }
}

extension NSLock {
    func withValue<T>(_ action: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try action() }
}

public struct Profile: Codable, Identifiable, Equatable {
    public var id: UUID = UUID()
    public var name = ""
    public var proxy = ProxySettings()
    public var host = ""
    public var port = 5555
    public var maxSize = 1600
    public var bitrate = 6
    public var fps = 60
    public var codec = "h264"
    public var showNavigation = true
    public var viewOnly = false
    public var syncRotation = true
    public var forwardAudio = true
    public var forwardMic = false
    public var stayAwake = true
    /// Run Samsung DeX (or Android desktop) on a new virtual display sized to this screen, instead of mirroring the phone.
    public var desktop = false
    /// Keyboard and mouse only: no video; the iPad's mouse and keyboard drive the phone's own screen while DexPad is active.
    public var inputOnly = false
    /// "WxH/dpi" for the virtual display; set from the local screen at connect time.
    public var desktopSize = ""
    /// Custom virtual-display DPI for DeX (0 = auto from screen scale, or 160...480).
    public var desktopDpi = 380
    /// Map iPad hardware keyboard Command key to Android Ctrl for desktop shortcuts.
    public var mapCmdToCtrl = true
    /// Use natural scroll direction for trackpad/mouse wheel.
    public var naturalScroll = true
    /// Scroll speed multiplier (0.25...3.0).
    public var scrollSpeed: Double = 1.0
    /// Show live telemetry/FPS HUD overlay while connected.
    public var showHud = false
    /// Paired Android device GUID from Wireless Debugging pairing (if paired in-app).
    public var deviceGuid = ""
    /// Stable mDNS service name prefix (e.g. "adb-<serial>-") for dynamic-port auto-discovery.
    public var servicePrefix = ""

    public init() {}
    public init(from decoder: Decoder) throws {
        self.init(); let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? id
        proxy = try values.decodeIfPresent(ProxySettings.self, forKey: .proxy) ?? proxy
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? name
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? host
        port = try values.decodeIfPresent(Int.self, forKey: .port) ?? port
        maxSize = try values.decodeIfPresent(Int.self, forKey: .maxSize) ?? maxSize
        bitrate = try values.decodeIfPresent(Int.self, forKey: .bitrate) ?? bitrate
        fps = try values.decodeIfPresent(Int.self, forKey: .fps) ?? fps
        codec = try values.decodeIfPresent(String.self, forKey: .codec) ?? codec
        showNavigation = try values.decodeIfPresent(Bool.self, forKey: .showNavigation) ?? showNavigation
        viewOnly = try values.decodeIfPresent(Bool.self, forKey: .viewOnly) ?? viewOnly
        syncRotation = try values.decodeIfPresent(Bool.self, forKey: .syncRotation) ?? syncRotation
        forwardAudio = try values.decodeIfPresent(Bool.self, forKey: .forwardAudio) ?? forwardAudio
        forwardMic = try values.decodeIfPresent(Bool.self, forKey: .forwardMic) ?? forwardMic
        stayAwake = try values.decodeIfPresent(Bool.self, forKey: .stayAwake) ?? stayAwake
        desktop = try values.decodeIfPresent(Bool.self, forKey: .desktop) ?? desktop
        inputOnly = try values.decodeIfPresent(Bool.self, forKey: .inputOnly) ?? inputOnly
        desktopSize = try values.decodeIfPresent(String.self, forKey: .desktopSize) ?? desktopSize
        desktopDpi = try values.decodeIfPresent(Int.self, forKey: .desktopDpi) ?? desktopDpi
        mapCmdToCtrl = try values.decodeIfPresent(Bool.self, forKey: .mapCmdToCtrl) ?? mapCmdToCtrl
        naturalScroll = try values.decodeIfPresent(Bool.self, forKey: .naturalScroll) ?? naturalScroll
        scrollSpeed = try values.decodeIfPresent(Double.self, forKey: .scrollSpeed) ?? scrollSpeed
        showHud = try values.decodeIfPresent(Bool.self, forKey: .showHud) ?? showHud
        deviceGuid = try values.decodeIfPresent(String.self, forKey: .deviceGuid) ?? deviceGuid
        servicePrefix = try values.decodeIfPresent(String.self, forKey: .servicePrefix) ?? servicePrefix
    }
    public func validate() throws {
        try proxy.validate()
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !host.contains("://"), !host.contains(where: { $0.isWhitespace || $0 == "/" }), (1...65535).contains(port) else { throw ScrcpyError.message("Invalid host or ADB port") }
        guard (maxSize == 0 || (256...8192).contains(maxSize)),
              (1...100).contains(bitrate),
              (1...120).contains(fps),
              ["h264", "h265"].contains(codec),
              (desktopDpi == 0 || (160...480).contains(desktopDpi)),
              (0.25...3.0).contains(scrollSpeed),
              !desktop || desktopSize.range(of: #"^[0-9]{3,5}x[0-9]{3,5}/[0-9]{2,3}$"#, options: .regularExpression) != nil
        else { throw ScrcpyError.message("Invalid video settings") }
    }
}

public enum Control {
    public static func key(action: UInt8, code: UInt32, meta: UInt32 = 0, repeat count: UInt32 = 0) -> Data {
        var result = Data([0, action]); result.appendBE(code); result.appendBE(count); result.appendBE(meta); return result
    }
    public static func chord(_ code: UInt32, meta: UInt32 = 0) -> Data {
        let codes: [UInt32] = [113, 57, 59, 117], masks: [UInt32] = [0x3000, 0x12, 0x41, 0x30000]
        var out = Data(), active = meta & ~UInt32(0x33053)
        for (keyCode, mask) in zip(codes, masks) where meta & mask != 0 { active |= mask; out += key(action: 0, code: keyCode, meta: active) }
        out += key(action: 0, code: code, meta: meta); out += key(action: 1, code: code, meta: meta)
        for i in codes.indices.reversed() where meta & masks[i] != 0 { active &= ~masks[i]; out += key(action: 1, code: codes[i], meta: active) }
        return out
    }
    /// scrcpy TYPE_SET_CLIPBOARD (type 9): u64 sequence + u8 paste + u32 length + UTF-8 payload.
    public static func setClipboard(_ text: String, sequence: UInt64 = 0, paste: Bool = false) throws -> Data {
        let bytes = Data(text.utf8); guard bytes.count <= 65536 else { throw ScrcpyError.message("Text exceeds 64 KiB") }
        var out = Data([9]); out.appendBE(sequence); out.append(paste ? 1 : 0); out.appendBE(UInt32(bytes.count)); out += bytes; return out
    }
    public static func paste(_ text: String) throws -> Data {
        try setClipboard(text, sequence: 0, paste: true)
    }
    // scrcpy 5.0.1: type 10 followed by a one-byte boolean (not a power-mode enum).
    public static func displayPower(_ on: Bool) -> Data { Data([10, on ? 1 : 0]) }
    // Clear scrcpy's keep-display-off flag before WAKEUP, otherwise the server schedules another display-off.
    // WAKEUP only wakes the device; POWER would put an already awake device to sleep.
    public static func wakeDisplay() -> Data { displayPower(true) + chord(224) }
    public static func powerKey() -> Data { displayPower(true) + chord(26) }
    /// scrcpy's POINTER_ID_MOUSE (-1): the server injects these as SOURCE_MOUSE, so DeX shows its cursor and right-click menus.
    public static let mousePointer = UInt64.max
    /// Dedicated pointer ID (-2 / 0xfffffffffffffffe) for Apple Pencil / stylus touch events with pressure.
    public static let stylusPointer = UInt64.max - 1
    public static func touch(action: UInt8, pointer: UInt64, x: Int, y: Int, width: Int, height: Int, pressure: Double, actionButton: UInt32 = 0, buttons: UInt32 = 0) -> Data {
        var out = Data([2, action]); out.appendBE(pointer); out.appendBE(UInt32(clamping: x)); out.appendBE(UInt32(clamping: y)); out.appendBE(UInt16(clamping: width)); out.appendBE(UInt16(clamping: height)); out.appendBE(UInt16((min(1, max(0, pressure)) * 65535).rounded())); out.appendBE(actionButton); out.appendBE(buttons); return out
    }
    /// Scroll in notches; scrcpy 5.0.1 reads i16 fixed point and multiplies by 16.
    public static func scroll(x: Int, y: Int, width: Int, height: Int, h: Double, v: Double, buttons: UInt32 = 0) -> Data {
        func fixed(_ notches: Double) -> UInt16 { UInt16(bitPattern: Int16(max(-32768, min(32767, (notches / 16 * 32768).rounded())))) }
        var out = Data([3]); out.appendBE(UInt32(clamping: x)); out.appendBE(UInt32(clamping: y)); out.appendBE(UInt16(clamping: width)); out.appendBE(UInt16(clamping: height)); out.appendBE(fixed(h)); out.appendBE(fixed(v)); out.appendBE(buttons); return out
    }
    /// Resize a flex_display virtual display (scrcpy TYPE_RESIZE_DISPLAY).
    public static func resizeDisplay(width: Int, height: Int) -> Data { var out = Data([21]); out.appendBE(UInt16(clamping: width)); out.appendBE(UInt16(clamping: height)); return out }
    /// Virtual HID mouse (scrcpy UHID_CREATE) for the phone's own screen. Android draws a real cursor on display 0
    /// for it, even while DeX runs on a virtual display. Report: 3 buttons, 16-bit X/Y, 8-bit wheel.
    public static func uhidMouseCreate(id: UInt16 = 2) -> Data {
        let descriptor: [UInt8] = [0x05,0x01,0x09,0x02,0xA1,0x01,0x09,0x01,0xA1,0x00,0x05,0x09,0x19,0x01,0x29,0x03,0x15,0x00,0x25,0x01,0x95,0x03,0x75,0x01,0x81,0x02,0x95,0x01,0x75,0x05,0x81,0x03,
                                   0x05,0x01,0x09,0x30,0x09,0x31,0x16,0x01,0x80,0x26,0xFF,0x7F,0x75,0x10,0x95,0x02,0x81,0x06,0x09,0x38,0x15,0x81,0x25,0x7F,0x75,0x08,0x95,0x01,0x81,0x06,0xC0,0xC0]
        let name = Data("DexPad mouse".utf8)
        var out = Data([12]); out.appendBE(id); out.appendBE(UInt16(0x18d1)); out.appendBE(UInt16(0x4ee7)); out.append(UInt8(name.count)); out += name
        out.appendBE(UInt16(descriptor.count)); out += descriptor; return out
    }
    /// Virtual HID boot keyboard (scrcpy UHID_CREATE): standard 8-byte boot keyboard report
    /// (modifiers, reserved, 6 simultaneous HID Usage Page 0x07 keycodes).
    public static func uhidKeyboardCreate(id: UInt16 = 3) -> Data {
        let descriptor: [UInt8] = [0x05,0x01,0x09,0x06,0xA1,0x01,0x05,0x07,0x19,0xE0,0x29,0xE7,0x15,0x00,0x25,0x01,0x75,0x01,0x95,0x08,0x81,0x02,
                                   0x75,0x08,0x95,0x01,0x81,0x01,0x05,0x07,0x19,0x00,0x29,0x65,0x15,0x00,0x25,0x65,0x75,0x08,0x95,0x06,0x81,0x00,0xC0]
        let name = Data("DexPad keyboard".utf8)
        var out = Data([12]); out.appendBE(id); out.appendBE(UInt16(0x18d1)); out.appendBE(UInt16(0x4ee8)); out.append(UInt8(name.count)); out += name
        out.appendBE(UInt16(descriptor.count)); out += descriptor; return out
    }
    /// UHID_INPUT for the boot keyboard above: 8-byte report [modifiers, 0x00, k0..k5].
    public static func uhidKeyboardInput(id: UInt16 = 3, modifiers: UInt8, keys: [UInt8]) -> Data {
        var report = [UInt8](repeating: 0, count: 8)
        report[0] = modifiers
        for i in 0..<min(6, keys.count) { report[2 + i] = keys[i] }
        var out = Data([13]); out.appendBE(id); out.appendBE(UInt16(8)); out.append(contentsOf: report); return out
    }
    /// Virtual HID gamepad (scrcpy UHID_CREATE).
    /// 13-byte report layout (little-endian):
    ///   [0..1]  u16  16 buttons (bits 0..15)
    ///   [2]     u8   Hat switch (low 4 bits: 0=N, 1=NE, 2=E, 3=SE, 4=S, 5=SW, 6=W, 7=NW, 8=centered)
    ///   [3..4]  i16  Left stick X  (-32767...32767)
    ///   [5..6]  i16  Left stick Y  (-32767...32767)
    ///   [7..8]  i16  Right stick X (-32767...32767, HID Z)
    ///   [9..10] i16  Right stick Y (-32767...32767, HID Rz)
    ///   [11]    u8   L2 trigger    (0...255, HID Simulation Brake)
    ///   [12]    u8   R2 trigger    (0...255, HID Simulation Accelerator)
    public static func uhidGamepadCreate(id: UInt16 = 4) -> Data {
        let descriptor: [UInt8] = [
            0x05, 0x01,             // Usage Page (Generic Desktop)
            0x09, 0x05,             // Usage (Game Pad)
            0xA1, 0x01,             // Collection (Application)
            // 16 buttons (2 bytes)
            0x05, 0x09,             //   Usage Page (Button)
            0x19, 0x01,             //   Usage Minimum (1)
            0x29, 0x10,             //   Usage Maximum (16)
            0x15, 0x00,             //   Logical Minimum (0)
            0x25, 0x01,             //   Logical Maximum (1)
            0x75, 0x01,             //   Report Size (1)
            0x95, 0x10,             //   Report Count (16)
            0x81, 0x02,             //   Input (Data, Var, Abs)
            // Hat switch (4 bits) + 4-bit padding (1 byte)
            0x05, 0x01,             //   Usage Page (Generic Desktop)
            0x09, 0x39,             //   Usage (Hat switch)
            0x15, 0x00,             //   Logical Minimum (0)
            0x25, 0x07,             //   Logical Maximum (7)
            0x35, 0x00,             //   Physical Minimum (0)
            0x46, 0x3B, 0x01,       //   Physical Maximum (315)
            0x65, 0x14,             //   Unit (Eng Rot: Angular Pos)
            0x75, 0x04,             //   Report Size (4)
            0x95, 0x01,             //   Report Count (1)
            0x81, 0x42,             //   Input (Data, Var, Abs, Null State)
            0x75, 0x04,             //   Report Size (4)
            0x95, 0x01,             //   Report Count (1)
            0x81, 0x03,             //   Input (Const, Var, Abs)
            // 4 thumbstick axes: X, Y, Z, Rz (8 bytes)
            0x05, 0x01,             //   Usage Page (Generic Desktop)
            0x09, 0x30,             //   Usage (X)
            0x09, 0x31,             //   Usage (Y)
            0x09, 0x32,             //   Usage (Z)
            0x09, 0x35,             //   Usage (Rz)
            0x16, 0x01, 0x80,       //   Logical Minimum (-32767)
            0x26, 0xFF, 0x7F,       //   Logical Maximum (32767)
            0x75, 0x10,             //   Report Size (16)
            0x95, 0x04,             //   Report Count (4)
            0x81, 0x02,             //   Input (Data, Var, Abs)
            // 2 analog triggers: Brake (L2), Accelerator (R2) (2 bytes)
            0x05, 0x02,             //   Usage Page (Simulation Controls)
            0x09, 0xC5,             //   Usage (Brake)
            0x09, 0xC4,             //   Usage (Accelerator)
            0x15, 0x00,             //   Logical Minimum (0)
            0x26, 0xFF, 0x00,       //   Logical Maximum (255)
            0x75, 0x08,             //   Report Size (8)
            0x95, 0x02,             //   Report Count (2)
            0x81, 0x02,             //   Input (Data, Var, Abs)
            0xC0                    // End Collection
        ]
        let name = Data("DexPad gamepad".utf8)
        var out = Data([12]); out.appendBE(id); out.appendBE(UInt16(0x18d1)); out.appendBE(UInt16(0x4ee9)); out.append(UInt8(name.count)); out += name
        out.appendBE(UInt16(descriptor.count)); out += descriptor; return out
    }
    /// Build a 13-byte HID report matching `uhidGamepadCreate`.
    public static func uhidGamepadReport(buttons: UInt16 = 0, hat: UInt8 = 8, lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0, l2: UInt8 = 0, r2: UInt8 = 0) -> Data {
        var report = Data(capacity: 13)
        report.appendUInt16LE(buttons)
        report.append(hat & 0x0F)
        report.appendUInt16LE(UInt16(bitPattern: max(-32767, lx)))
        report.appendUInt16LE(UInt16(bitPattern: max(-32767, ly)))
        report.appendUInt16LE(UInt16(bitPattern: max(-32767, rx)))
        report.appendUInt16LE(UInt16(bitPattern: max(-32767, ry)))
        report.append(l2)
        report.append(r2)
        return report
    }
    /// UHID_INPUT for a gamepad report.
    public static func uhidGamepadInput(id: UInt16 = 4, report: Data) -> Data {
        var out = Data([13]); out.appendBE(id); out.appendBE(UInt16(clamping: report.count)); out += report; return out
    }
    public static func uhidDestroy(id: UInt16) -> Data { var out = Data([14]); out.appendBE(id); return out }
    /// UHID_INPUT for the mouse above; HID report fields are little-endian.
    public static func uhidMouse(id: UInt16 = 2, buttons: UInt8, dx: Int, dy: Int, wheel: Int = 0) -> Data {
        // The descriptor's logical range is ±32767 and ±127.
        let x = UInt16(bitPattern: Int16(max(-32767, min(32767, dx)))), y = UInt16(bitPattern: Int16(max(-32767, min(32767, dy))))
        var out = Data([13]); out.appendBE(id); out.appendBE(UInt16(6))
        out += [buttons & 7, UInt8(x & 0xff), UInt8(x >> 8), UInt8(y & 0xff), UInt8(y >> 8), UInt8(bitPattern: Int8(max(-127, min(127, wheel))))]; return out
    }
}

/// Framed messages sent by scrcpy-server back to the client over the control socket.
public enum DeviceMessage: Equatable {
    case clipboard(String)
    case ackClipboard(UInt64)
    case uhidOutput(id: UInt16, data: Data)

    public static func read(from stream: AdbStream) throws -> DeviceMessage {
        try decode { try stream.read($0) }
    }

    public static func decode(from read: (Int) throws -> Data) throws -> DeviceMessage {
        let type = try read(1)[0]
        switch type {
        case 0: // TYPE_CLIPBOARD: u32BE len + UTF-8
            let length = Int(try read(4).uint32BE())
            guard length >= 0 && length <= 256 * 1024 else { throw ScrcpyError.message("Invalid clipboard length") }
            let payload = length > 0 ? try read(length) : Data()
            return .clipboard(String(decoding: payload, as: UTF8.self))
        case 1: // TYPE_ACK_CLIPBOARD: u64BE sequence
            let seq = try read(8).uint64BE()
            return .ackClipboard(seq)
        case 2: // TYPE_UHID_OUTPUT: u16BE id + u16BE size + data
            let header = try read(4)
            let id = header.uint16BE(0), size = Int(header.uint16BE(2))
            let payload = size > 0 ? try read(size) : Data()
            return .uhidOutput(id: id, data: payload)
        default:
            throw ScrcpyError.message("Unknown device message type \(type)")
        }
    }
}

public struct VideoFrame {
    public let bytes: Data
    public let pts: UInt64
    public let config: Bool
    public let keyframe: Bool
}

public enum AnnexB {
    public static func units(_ data: Data) -> [Data] {
        let bytes = [UInt8](data); var starts: [(Int, Int)] = []; var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0 && bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 { starts.append((index, index + 3)); index += 3; continue }
                if index + 3 < bytes.count && bytes[index + 2] == 0 && bytes[index + 3] == 1 { starts.append((index, index + 4)); index += 4; continue }
            }
            index += 1
        }
        return starts.enumerated().compactMap { i, start in
            let end = i + 1 < starts.count ? starts[i + 1].0 : bytes.count
            return end > start.1 ? Data(bytes[start.1..<end]) : nil
        }
    }
    public static func lengthPrefixed(_ units: [Data]) -> Data {
        var result = Data(); for unit in units { result.appendBE(UInt32(unit.count)); result += unit }; return result
    }
}

public struct KeyStroke: Equatable {
    public let code: UInt32
    public let meta: UInt32
    public static func character(_ character: Character) -> KeyStroke? {
        let text = String(character), lower = text.lowercased()
        if let scalar = lower.unicodeScalars.first, lower.utf8.count == 1, (97...122).contains(scalar.value) { return KeyStroke(code: scalar.value - 97 + 29, meta: text != lower ? 0x41 : 0) }
        if let value = Int(text), (0...9).contains(value) { return KeyStroke(code: UInt32(7 + value), meta: 0) }
        let plain = [",":55, ".":56, "`":68, "-":69, "=":70, "[":71, "]":72, "\\":73, ";":74, "'":75, "/":76, " ":62]
        if let code = plain[text] { return KeyStroke(code: UInt32(code), meta: 0) }
        let shifted: [String: UInt32] = ["!":8,"@":9,"#":10,"$":11,"%":12,"^":13,"&":14,"*":15,"(":16,")":7,"~":68,"_":69,"+":70,"{":71,"}":72,"|":73,":":74,"\"":75,"?":76,"<":55,">":56]
        if let code = shifted[text] { return KeyStroke(code: code, meta: 0x41) }
        return nil
    }
}
