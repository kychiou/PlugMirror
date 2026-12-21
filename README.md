# PlugMirror

English | [日本語](README.ja.md) | [简体中文](README.zh-CN.md) | [繁體中文](README.zh-TW.md)

Mirror and control Android devices from your Mac over USB.

## Features

- Mirror several devices at once, each in its own window
- Control the device with mouse and keyboard
- Take screenshots and record the screen to MP4, with or without audio
- Play the device's audio on the Mac (Android 11+; Android 11 and 12 go silent meanwhile)
- Rotate, lock / wake, turn off the device screen, Stay Awake, Show Taps, copy Logcat
- Install an APK by dragging it onto the window
- Connect over Wi-Fi
- English, 日本語, 简体中文, 繁體中文

## Requirements

- Mac with Apple silicon, macOS 14 or later
- adb: `brew install --cask android-platform-tools`
- Android device with USB debugging turned on

## Install

Build the app (needs Xcode 27):

```bash
./scripts/build.sh
```

Then move `build/PlugMirror.app` to `/Applications`.

If you copy the app to another Mac, macOS blocks it the first time: go to **System Settings → Privacy & Security** and click **Open Anyway**.

## Usage

Connect a device and click **View** in the My Devices window. The window's toolbar has Screenshot, Record and Audio; the gear menu has the device controls and Settings.

| Mac | Device |
| --- | --- |
| Click, drag | Tap, swipe |
| Right-click | Back |
| Scroll | Scroll |
| Control-drag | Pinch |
| Type | ASCII text, Return, Delete, arrow keys |
| ⌘V | Paste (any text) |
| Drop an `.apk` | Install |

To connect over Wi-Fi, choose **Connect over Wi-Fi** from the device's **⋯** menu while it is on USB and on the same network.

If PlugMirror can't find adb, choose **PlugMirror → Choose adb Location…**.

## License

PlugMirror is licensed under the [Apache License 2.0](LICENSE).

## Acknowledgments

PlugMirror bundles the device-side server from [scrcpy](https://github.com/Genymobile/scrcpy) v5.1, Copyright © 2018 Genymobile and © 2018–2026 Romain Vimont, licensed under the Apache License 2.0. Its license and copyright notice are in [`Resources/scrcpy-server-LICENSE.txt`](Resources/scrcpy-server-LICENSE.txt) and are included in the app. PlugMirror is not affiliated with the scrcpy project.
