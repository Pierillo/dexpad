# DexPad

Use an iPad as the screen, keyboard and trackpad for Samsung DeX running on a Galaxy phone. Plug the phone into the iPad with a USB-C cable and the DeX desktop appears full screen on the iPad, with the phone's own screen turned off (or used as a second screen; see phone screen mode).

<img src="docs/assets/dexpad.jpg" width="600" alt="DeX from a Galaxy Z Fold 8 on an iPad with a keyboard, showing the phone's camera view">

Built and tested with a Galaxy Z Fold 8 (One UI 8) and an iPad on iPadOS 27.

DexPad is a fork of [scrcpy-ios](https://github.com/moteng-network/scrcpy-ios), a native iPhone and iPad client for [scrcpy](https://github.com/Genymobile/scrcpy). It is GPL-3.0 like its upstream. The upstream README is kept as [README.upstream.md](README.upstream.md) (中文) and [README.en.md](README.en.md) (English); the other files in [docs/](docs/README.md) are upstream's documentation and still apply. DexPad is not on the App Store: you build and install it yourself with a free or paid Apple developer account.

## What it does

- Starts a DeX desktop on a new virtual display sized to the iPad screen and shows it full screen.
- Turns the phone's panels off while connected and keeps DeX awake. **Screen on** in the side tray lights the phone again.
- Hardware keyboard with real key down/up, modifiers, caps lock and auto-repeat: Ctrl/Alt/Cmd shortcuts, Alt-Tab and arrow keys work in DeX.
- Trackpad or mouse acts as a real Android mouse: hover, left/right/middle click, two-finger scroll. The iPad pointer is hidden so only the DeX cursor shows.
- Resizes DeX when the iPad rotates or its window changes size.
- **Phone screen mode:** the phone button in the side column hands the mouse and keyboard to the phone's own screen, next to DeX. Push the mouse off its left edge, or touch the iPad, to come back. Cmd-. is Back, Cmd-Return is Home; the ? button lists all shortcuts. Turn off the iPad's Cursor and Keyboard (Universal Control) first, or the mouse stutters.
- **Keyboard and mouse only:** an option with no video. While DexPad is the focused app or Stage Manager window, the iPad's mouse and keyboard drive the phone's own screen; Cmd-Tab or click another window to get them back. It stays connected in the background (looped silence, mixed with other audio), so switching back is instant. Shrink its window as small as Stage Manager allows.
- **Plug and go over USB-C.** The phone shares a network link over the cable (USB tethering) and the app finds it and connects. No Wi-Fi is needed.
- Also works over Wi-Fi by typing the phone's address.

## Setup

You need: a Samsung phone with DeX (One UI 8 or later runs DeX on the virtual display this uses), an iPad with USB-C, a Mac with Xcode, and once, a computer with [adb](https://developer.android.com/tools/releases/platform-tools).

### Phone (Android) side

1. Turn on Developer options (Settings › About phone › Software information › tap **Build number** seven times).
2. In Developer options:
   - turn on **USB debugging**
   - set **Default USB configuration** to **USB tethering**
3. Connect the phone to a computer with a cable and run, once:
   ```sh
   adb shell settings put global tether_force_usb_functions 1
   adb tcpip 5555
   ```
   The first line makes USB tethering use NCM, which iPadOS understands; Android's default (RNDIS) does not work with iPads. It survives reboots.
   The second line makes adb listen on port 5555, which is how the iPad talks to the phone. **It does not survive a reboot**: run `adb tcpip 5555` again from a computer after the phone restarts.

### iPad side

1. Build and install the app (next section).
2. Open DexPad. **DeX desktop** is on by default.
3. Unlock the phone and plug it into the iPad. The first time, the phone asks **Allow USB debugging?** for the iPad's key: tick **Always allow from this computer** and tap **Allow**. The phone must be unlocked when this prompt arrives (see [Troubleshooting](#troubleshooting)).

### Build and install

```sh
python3 scripts/prepare-resources.py      # downloads the scrcpy server
scripts/build-crypto.sh macosx            # BoringSSL for the tests
scripts/build-crypto.sh iphoneos          # BoringSSL for the device build
xcrun swift test                          # core protocol tests
xcodegen generate                         # https://github.com/yonaskolb/XcodeGen
xcodebuild -project Scrcpy.xcodeproj -scheme Scrcpy -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/device \
  DEVELOPMENT_TEAM=<your team id> BUNDLE_ID_PREFIX=<your reverse-DNS prefix> \
  CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates build
xcrun devicectl device install app --device <iPad UDID> \
  build/device/Build/Products/Release-iphoneos/Scrcpy.app
```

`BUNDLE_ID_PREFIX` defaults to `com.example`; set it to something you own, e.g. `com.yourname`. With a free Apple ID the install expires after 7 days; rebuild to renew.

## Daily use

- **USB:** unlock the phone, open DexPad, plug in. It connects within a few seconds. Unplug to end the session.
- **Wi-Fi:** enter the phone's IP address and port 5555, tap **Connect device**. Both devices must be on the same network.
- To use the phone in your hand while connected, tap **Screen on** in the side tray, or disconnect. Otherwise the app turns the phone's panel off again every few seconds.

### Travel and planes

The cable link needs no internet, so DexPad should work on a plane. Over USB tethering the phone can also share its internet with the iPad, including its own Wi-Fi (for example plane Wi-Fi), as long as the iPad is not on Wi-Fi itself. **Neither has been tested yet**: try both at home with the phone in airplane mode and Wi-Fi turned back on.

## Troubleshooting

- **No "Allow USB debugging?" prompt on the phone.** If the iPad first tried while the phone was locked, Android shelves the prompt and then silently skips every later one (`adbd_auth: prompt currently pending, skipping` in logcat). Turn **USB debugging** off and on in Developer options, unlock the phone, and connect again.
- **Plugging in does nothing.** The phone must be unlocked when plugged in: Android only applies the default USB configuration while unlocked. Check that the phone shows USB tethering on, and that `adb tcpip 5555` has been run since its last reboot.
- **iPad apps use the phone's internet when you don't want them to.** USB tethering shares the phone's connection with whatever it is plugged into. Join the iPad to Wi-Fi to prefer that, or set Default USB configuration back to **No data transfer**.
- **Keys stuck after Cmd-Tab.** Held keys are released when the app loses focus; tap a key again if one is still down.

## Security notes

- `adb tcpip 5555` makes the phone accept ADB connections on every network it joins, including public Wi-Fi. Only devices whose key you approved can connect, but avoid approving keys you don't recognise, and turn USB debugging off when you don't need DexPad.
- USB tethering shares the phone's internet with any computer you plug it into, not only the iPad. ADB stays locked to approved keys.

## How it works and what we learned

See [docs/dexpad.md](docs/dexpad.md).

## License

GPL-3.0, see [LICENSE](LICENSE). Third-party components and their licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
