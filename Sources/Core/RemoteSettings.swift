import Foundation

public struct DeviceTelemetry: Equatable, Sendable {
    public let batteryPercent: Int?
    public let tempCelsius: Double?
    public let display0Size: (Int, Int)?

    public init(batteryPercent: Int?, tempCelsius: Double?, display0Size: (Int, Int)?) {
        self.batteryPercent = batteryPercent
        self.tempCelsius = tempCelsius
        self.display0Size = display0Size
    }

    public static func == (lhs: DeviceTelemetry, rhs: DeviceTelemetry) -> Bool {
        lhs.batteryPercent == rhs.batteryPercent &&
        lhs.tempCelsius == rhs.tempCelsius &&
        lhs.display0Size?.0 == rhs.display0Size?.0 &&
        lhs.display0Size?.1 == rhs.display0Size?.1
    }
}

final class RemoteSettings {
    private let stream: AdbStream
    private let writer = DispatchQueue(label: "scrcpy.settings")
    private let ready = DispatchSemaphore(value: 0), exited = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stopping = false

    init(connection: AdbConnection, serverPath: String, videoPath: String, micPath: String, warning: @escaping (String) -> Void, failure: @escaping (Error) -> Void) throws {
        let command = """
        a=$(settings get system accelerometer_rotation </dev/null); r=$(settings get system user_rotation </dev/null); v=$(settings get global stay_on_while_plugged_in </dev/null); k=$(settings get secure show_ime_with_hard_keyboard </dev/null); kd=0;
        orig_file=/data/local/tmp/dexpad-orig-timeout;
        t=$(settings get system screen_off_timeout </dev/null);
        if [ -f "$orig_file" ]; then
          saved=$(cat "$orig_file" 2>/dev/null);
          case "$saved" in ''|*[!0-9]*) ;; *) if [ "$saved" -lt 86400000 ]; then t="$saved"; fi ;; esac;
        else
          case "$t" in ''|*[!0-9]*) ;; *) if [ "$t" -lt 86400000 ]; then echo "$t" > "$orig_file"; fi ;; esac;
        fi;
        s=$(wm size </dev/null | tail -n 1); s=${s##*: }; w=${s%x*}; h=${s#*x}; sdk=$(getprop ro.build.version.sdk </dev/null); rd=0; wd=0; manual=;
        restore_rotation(){ manual=; if [ "$rd" = 1 ]; then if [ "$r" = null ]; then settings delete system user_rotation </dev/null; else settings put system user_rotation "$r" </dev/null; fi; if [ "$a" = null ]; then settings delete system accelerometer_rotation </dev/null; else settings put system accelerometer_rotation "$a" </dev/null; fi; rd=0; fi; };
        restore_awake(){ if [ "$wd" = 1 ]; then if [ "$v" = null ]; then settings delete global stay_on_while_plugged_in </dev/null; else settings put global stay_on_while_plugged_in "$v" </dev/null; fi; wd=0; fi; };
        restore_ime(){ if [ "$kd" = 1 ]; then if [ "$k" = null ]; then settings delete secure show_ime_with_hard_keyboard </dev/null; else settings put secure show_ime_with_hard_keyboard "$k" </dev/null; fi; kd=0; fi; };
        restore_timeout(){ case "$t" in ''|*[!0-9]*) ;; *) if [ "$t" -lt 86400000 ]; then settings put system screen_off_timeout "$t" </dev/null; rm -f "$orig_file"; fi ;; esac; };
        apply_rotation(){ rd=1; if [ "$sdk" -ge 29 ]; then wm user-rotation lock "$1" </dev/null; else settings put system accelerometer_rotation 0 </dev/null; settings put system user_rotation "$1" </dev/null; fi; };
        trap 'restore_rotation; restore_awake; restore_ime; restore_timeout; rm -f \(serverPath) \(videoPath) \(micPath)' EXIT; trap 'exit' HUP INT TERM; echo READY;
        while IFS= read -r d; do case "$d" in q) break;; r) restore_rotation;; w0) restore_awake;; w1) wd=1; settings put global stay_on_while_plugged_in 7 </dev/null;; k0) restore_ime;; k1) kd=1; settings put secure show_ime_with_hard_keyboard 0 </dev/null;;
        0|1) manual=; if [ "$w" -gt "$h" ]; then d=$((1-d)); fi; apply_rotation "$d";;
        L|R) rd=1; if [ -n "$manual" ]; then c=$manual; elif [ "$sdk" -ge 29 ]; then wm user-rotation lock </dev/null; c=$(trap - EXIT HUP INT TERM; settings get system user_rotation </dev/null); else c=$(trap - EXIT HUP INT TERM; dumpsys input </dev/null | sed -n 's/.*SurfaceOrientation: *\\([0-3]\\).*/\\1/p' | head -n 1); fi;
        case "$c" in 0|1|2|3) if [ "$d" = L ]; then c=$(((c+3)%4)); else c=$(((c+1)%4)); fi; apply_rotation "$c"; manual=$c;; *) restore_rotation; echo ROTATION_FAILED;; esac;; esac; echo APPLIED:$d; done
        """
        stream = try connection.open("shell:" + command)
        Thread.detachNewThread { [self] in
            var pending = Data()
            do {
                while true {
                    pending += try stream.readChunk()
                    while let index = pending.firstIndex(of: 10) {
                        let line = String(decoding: pending.prefix(upTo: index), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        pending.removeSubrange(...index)
                        if line == "READY" { ready.signal() }
                        if line == "ROTATION_FAILED" { warning("Remote rotation is unavailable") }
                    }
                }
            } catch { if !lock.withValue({ stopping }) { failure(error) } }
            exited.signal()
        }
        guard ready.wait(timeout: .now() + 10) == .success else { stream.close(); throw ScrcpyError.message("Remote settings service did not start") }
    }

    func send(_ value: String) { writer.async { [self] in guard !lock.withValue({ stopping }) else { return }; try? stream.write(Data((value + "\n").utf8)) } }

    func finish() {
        lock.withValue { stopping = true }
        let done = DispatchSemaphore(value: 0)
        writer.async { [self] in try? stream.write(Data("q\n".utf8)); try? stream.flush(timeout: 1); done.signal() }
        _ = done.wait(timeout: .now() + 2); _ = exited.wait(timeout: .now() + 2); stream.close()
    }

    func cancel() { lock.withValue { stopping = true }; stream.close() }

    /// Lightweight on-demand telemetry query (battery level, temperature in C, and optionally display 0 size).
    static func queryTelemetry(connection: AdbConnection, includeDisplaySize: Bool = false) -> DeviceTelemetry? {
        let cmd = includeDisplaySize
            ? "dumpsys battery 2>/dev/null | grep -E 'level:|temperature:'; wm size 2>/dev/null"
            : "dumpsys battery 2>/dev/null | grep -E 'level:|temperature:'"
        guard let output = try? connection.shell(cmd, timeout: 4), !output.isEmpty else { return nil }
        return parseTelemetry(output)
    }

    static func parseTelemetry(_ output: String) -> DeviceTelemetry {
        var battery: Int?
        var temp: Double?
        var physicalSize: (Int, Int)?
        var overrideSize: (Int, Int)?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("level:") {
                let value = line.dropFirst("level:".count).trimmingCharacters(in: .whitespaces)
                if let parsed = Int(value), (0...100).contains(parsed) { battery = parsed }
            } else if line.hasPrefix("temperature:") {
                let value = line.dropFirst("temperature:".count).trimmingCharacters(in: .whitespaces)
                if let tenths = Int(value), (-200...1000).contains(tenths) { temp = Double(tenths) / 10.0 }
            } else if line.hasPrefix("Physical size:") || line.hasPrefix("Override size:") {
                let isOverride = line.hasPrefix("Override size:")
                if let colon = line.firstIndex(of: ":") {
                    let dims = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    let parts = dims.split(separator: "x")
                    if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
                        if isOverride { overrideSize = (w, h) } else { physicalSize = (w, h) }
                    }
                }
            }
        }
        return DeviceTelemetry(batteryPercent: battery, tempCelsius: temp, display0Size: overrideSize ?? physicalSize)
    }
}
