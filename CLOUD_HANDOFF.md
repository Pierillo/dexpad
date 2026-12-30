# Cloud Handoff — DexPad (`Pierillo/dexpad`)

## Objective & Current State
- **Goal:** Evolve a personal fork of `ericmigi/dexpad` for Samsung DeX on iPad Pro 11" paired with a Galaxy S25 Ultra.
- **State:** All v2 upgrades are implemented, verified (30/30 `CoreTests`, zero-warning iOS Release archive), and pushed on `feat/ipad-s25-pro`.
- **Upgrades included:** `scrcpy-server v5.2` + `vd_desktop_mode=true`, edge-to-edge fullscreen DeX, 1:1 native pixels (`2384x1664`), DeX DPI picker (`280/320/380/420`), `120Hz` ProMotion (`H.265 / 36 Mbps`), async real-time `VideoToolbox`, `raw`/`opus` audio on dedicated ADB link, Spanish UHID keyboard + `Cmd->Ctrl` (`Cmd+.` = `Esc`), bidirectional clipboard, Apple Pencil stylus (pressure + palm rejection), 3-finger gestures + natural scroll, UHID Gamepad passthrough, Drag & Drop + file picker push to `/sdcard/Download/`, 1-tap screenshot, live HUD, mDNS `_adb-tls-connect._tcp` + Hotspot chip, 15s background grace, and backoff auto-reconnect.

## Hardware & Verified Constraints
- **Client:** iPad Pro 11" (3rd gen, M1, 120Hz, physical `2388x1668`, More Space, iPadOS 27.x). Sideloaded via SideStore (`BUNDLE_ID_PREFIX=com.pierillo`, `com.pierillo.dexpad`).
- **Host:** Galaxy S25 Ultra (`SM-S938B`, Snapdragon 8 Elite, Android 17 / One UI 9.0, Spanish). Work Profile Outlook admin enforces `maximumTimeToUnlock=300000` (5 min).
- **One UI 9.0 desktop rule:** Virtual display windowing requires `scrcpy-server v5.2` + `vd_desktop_mode=true` (without it `WMShell` runs fullscreen).
- **USB-C NCM block on stock `SM-S938B` One UI 9.0:** Kernel creates `usb0`, while immutable `TetheringOverlay.apk` only matches `ncm\d` (`ERROR could not enable IpServer for function NCM`). Use Wi-Fi (`_adb-tls-connect._tcp` mDNS / `adb tcpip 5555`) or Mobile Hotspot.

## Repository & Sync
- **Repo:** `Pierillo/dexpad` (public fork of `ericmigi/dexpad`)
- **Branch:** `feat/ipad-s25-pro` (`main` mirrors `upstream/main`)
- **Sync upstream:** `git fetch upstream && git rebase upstream/main`
- **Commits:** English Conventional Commits only; NO `Co-Authored-By` or AI attribution.

## Cloud Build & Distribution
- Linux cloud containers cannot run `xcodebuild`; edit code in cloud and push to `feat/ipad-s25-pro`.
- `.github/workflows/build-ipa.yml` runs `xcrun swift test` on `macos-latest`, builds unsigned `DexPad.ipa`, and updates rolling release `latest` (`DexPad.ipa` + SideStore `source.json`: `https://github.com/Pierillo/dexpad/releases/download/latest/source.json`).
- **CI caveat:** First run (`52770747209`) was cancelled while queued due to `macos-latest` arm64 capacity limits. Fallback: re-run later or switch runner to `macos-15-intel`.

## Key Files (Repo-Relative)
- `AGENTS.md`, `project.yml`, `scripts/prepare-resources.py`, `.github/workflows/build-ipa.yml`
- `Sources/Core/`: `Binary.swift` (`Profile`, `Control`, `DeviceMessage`), `ScrcpySession.swift`, `AdbConnection.swift`, `AdbDiscovery.swift`, `LocalAddresses.swift`, `RemoteSettings.swift`, `AACDecoder.swift`
- `Sources/App/`: `AppModel.swift`, `RemoteCanvas.swift`, `VideoRenderer.swift`, `AudioBridge.swift`, `MirrorView.swift`, `FloatingTray.swift`, `AppViews.swift`, `SettingsViews.swift`, `PairingView.swift`

## Safety & Verification
- Never commit secrets, device IDs/serials, LAN IPs, `.ipa`, `build/`, `*.xcodeproj`, or `Resources/*.jar`.
- Verify protocol byte layouts against `scrcpy-server v5.2` when modifying `Control` or `DeviceMessage`, and release held keys/touches on disconnect/rotate/background.
