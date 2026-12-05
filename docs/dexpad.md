# DexPad: how it works and lessons learned

## Architecture

DexPad reuses scrcpy-ios end to end: an ADB client in Swift (`Sources/Core`), the stock scrcpy 5.0.1 server pushed to the phone, VideoToolbox decoding and a UIKit canvas for input. DeX support is a set of scrcpy server options plus input handling; there is no Android app of our own.

Server options added when **DeX desktop** is on (`ScrcpySession.swift`):

| Option | Why |
| --- | --- |
| `new_display=WxH/dpi` | Creates a virtual display. On One UI 8+, Samsung runs DeX on a scrcpy virtual display. Size comes from the iPad's landscape pixels; dpi is `scale × 120`. |
| `flex_display=true` | Lets the client resize the display later (control message `RESIZE_DISPLAY`, type 21). |
| `keep_active=true` | Keeps the virtual display group awake. It does **not** keep the phone itself from timing out. |
| `screen_off_timeout=86400000` | Stops the phone locking mid-session; scrcpy restores the old value on exit. |
| `max_size=0` | Stream the virtual display at native size. |

After the control channel opens, the client sends `SET_DISPLAY_POWER false` to turn the phone panels off. A 4-second watchdog re-sends a wake key plus display-power-off, because the phone may turn its panel back on (fold/unfold, notifications). The watchdog starts when the control channel opens, not on the first video frame: a sleeping phone never sends a first frame.

Input (`RemoteCanvas.swift`, `Binary.swift`):

- Keyboard: `INJECT_KEYCODE` with real down/up from `pressesBegan/Ended`, HID modifier usages 224–231 sent as Android modifier keycodes (`KEYCODE_CTRL_LEFT` …), meta state from `UIKey.modifierFlags`, caps lock tracked, client-side auto-repeat (0.45 s delay, 40 ms rate).
- Mouse: touch events with pointer id `-1` (`UInt64.max`), which scrcpy injects as `SOURCE_MOUSE`; `actionButton`/`buttons` carry left/right/middle. Hover comes from `UIHoverGestureRecognizer` (action 7). Scroll uses `INJECT_SCROLL` (i16 fixed point /16), 30 pt per notch.
- `UIApplicationSupportsIndirectInputEvents` is on so trackpad clicks arrive as indirect pointer touches with a button mask.
- Resize: `layoutSubviews` debounces 0.3 s, rounds to multiples of 8, and only sends once the session is ready.

Held keys are released (ordinary keys first, then modifiers) when the canvas loses first responder or the scene goes inactive, because iPadOS swallows key-ups for Cmd-Tab, Spotlight and sheets.

USB (`AppModel.swift`): an `NWPathMonitor` for `.wiredEthernet` fires when the phone's USB tether comes up. The app reads its own IPv4 address on that interface (ignoring 169.254.x.x, which appears before DHCP answers), then tries TCP port 5555 on every other host of the /24, 32 at a time with a 1 s timeout each. The first one that accepts is the phone. It connects without the saved profile's proxy. The monitor is off in the simulator and UI tests so it never scans a real LAN.

Teardown: a graceful disconnect lights the phone panel again. The settings shell (`RemoteSettings.swift`) records `screen_off_timeout` before the session and restores it from its `EXIT` trap, which also runs when the cable is pulled and adbd hangs up the shell, so the phone is never left with a 24-hour timeout. Rotation controls do nothing in DeX mode, so they can't rotate the phone's own panel.

## Lessons learned

- **iPadOS cannot speak ADB over a USB cable.** There is no API for an arbitrary USB device. The cable works because Android USB tethering makes the phone a USB network adapter, which iPadOS supports as wired Ethernet; ADB then runs over TCP on that link.
- **Tether with NCM, not RNDIS.** Android's "USB tethering" uses RNDIS by default, which iPadOS does not support. `settings put global tether_force_usb_functions 1` switches it to NCM. `svc usb setFunctions ncm` also works for a one-off test.
- **The tether subnet is random every time** (Android 11+), so the app discovers the phone instead of storing an address.
- **The phone cannot tell which USB host it is plugged into**, so "tether only to this iPad" is not possible without a privileged helper app. Accepted trade-off: any computer the phone is plugged into gets its internet; ADB stays locked to approved keys.
- **Default USB configuration only applies while the phone is unlocked.** Plug in unlocked.
- **The ADB "Allow debugging?" prompt is deferred while the phone is locked** (`startConfirmation: isLockScreenMode` in logcat). After that, adbd logs `adbd_auth: prompt currently pending, skipping` for every new attempt and no prompt ever shows. Fix: toggle USB debugging off and on (restarts adbd), then connect with the phone unlocked. `adb tcpip 5555` survived the toggle.
- **`adb tcpip 5555` is lost on reboot.** It needs a computer (or wireless-debugging pairing over Wi-Fi) to turn back on.
- **The phone locked after about 15 s during a DeX session** because `keep_active` only covers the virtual display. `screen_off_timeout` fixes that.
- **Display resize sent before the session is live is ignored or fails**, so resizes wait for `ready`.
- **The panel-off watchdog makes the phone unusable in hand** (screen goes black every 4 s). Use **Screen on** in the tray, or disconnect. Open item: back off automatically when the phone is used directly.
- The microphone-forwarding APK URL returned 404; it is optional now.
- **Core `Profile` defaults to mirroring**; the app opts new profiles into DeX. Defaulting DeX in core broke wireless pairing, which validates a bare `Profile()`.
- Testing: the iOS simulator can drive a real phone over network ADB using the host's adb key (`SCRCPY_TEST_ADBKEY`, debug builds only), which avoids a new auth prompt.

## Open items

- Watchdog should step back when the phone is used directly.
- The iPad pointer stays visible over letterbox bars (needs a pointer region for the video rect).
- A resize scheduled just before rotating back can fire with the stale size.
- Rotation controls are inert in DeX mode but still shown in the UI.
- Auto-reconnect after a dropped Wi-Fi session.
- A way to restore `adb tcpip 5555` after a phone reboot without a computer.
- Not yet tested: USB tethering with the phone in airplane mode; sharing plane Wi-Fi through the tether.
