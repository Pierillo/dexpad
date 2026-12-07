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

Phone screen mode (`RemoteCanvas.swift`, `ScrcpySession.startPhone`): the sidebar's phone button hands the mouse and keyboard to the phone's own screen (display 0) while DeX keeps running.

Keyboard-and-mouse-only (`Profile.inputOnly`): `ScrcpySession.run` skips the video server and starts only the phone-input server; the session is ready once it is up, and fails if it drops. The canvas enters phone mode when its window becomes key or its scene activates, and leaves on resign-key or scene inactive. Works in a Stage Manager window as well as full screen. In the background `AudioBridge.playSilence` keeps the app running.

- A second scrcpy server (`video=false audio=false control=true`) runs on display 0 over its **own** ADB TCP connection. Each ADB write waits for the phone's `OKAY`; on the shared connection those queue behind video frames and the cursor lagged by seconds.
- The mouse is a UHID device (`UHID_CREATE` id 2, 3 buttons, 16-bit X/Y, wheel). Android draws a real cursor for it on display 0. Injected absolute mouse events (pointer id -1) on display 0 move nothing visible.
- Movement comes from `GCMouse` deltas (×2) with the iPad pointer locked (`prefersPointerLocked`, patched onto the SwiftUI root hosting controller). Moves that pile up while a write waits are merged; a button change starts a new report.
- On entry the phone cursor is pinned to the left edge (one huge negative report) and moved half way down. Its x is then estimated from the deltas; pushing ~160 counts past the left edge, or touching the iPad, returns to DeX. Android's mouse curve is flat at `pointer_speed 0`, so the estimate holds roughly.
- Keys are injected on the phone server's display. iPadOS keeps Cmd-H, Cmd-Tab and Cmd-Space, and the Folio has no Esc, so Cmd-. / Cmd-[ / Cmd-Delete send Back and Cmd-Return Home. The sidebar's ? button lists the shortcuts.
- A UHID keyboard (id 3) is attached while in phone mode and `show_ime_with_hard_keyboard` is set to 0 (restored by the settings shell, also on exit), so tapping a text field doesn't open the on-screen keyboard.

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
- **Universal Control starves `GCMouse`.** With the iPad's Cursor and Keyboard (Settings › General › AirPlay & Continuity) on, pushing the pointer at a screen edge, or holding it locked, delivers only short bursts of mouse movement. Turn it off for phone screen mode.
- **Android's `hid` shell command silently does nothing on One UI**; scrcpy's UHID messages do work.
- Testing: the iOS simulator can drive a real phone over network ADB using the host's adb key (`SCRCPY_TEST_ADBKEY`, debug builds only), which avoids a new auth prompt.

## Open items

- Watchdog should step back when the phone is used directly.
- The iPad pointer stays visible over letterbox bars (needs a pointer region for the video rect).
- A resize scheduled just before rotating back can fire with the stale size.
- Rotation controls are inert in DeX mode but still shown in the UI.
- Auto-reconnect after a dropped Wi-Fi session.
- A way to restore `adb tcpip 5555` after a phone reboot without a computer.
- Not yet tested: USB tethering with the phone in airplane mode; sharing plane Wi-Fi through the tether.
