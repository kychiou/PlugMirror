# Contributing

## Build and test

Requires Xcode 27 (Swift 6.4 tools).

```bash
./scripts/build.sh         # build/PlugMirror.app, signed ad hoc
./scripts/build.sh debug   # same, debug configuration
swift test                 # no device needed
./scripts/package-dmg.sh   # build/PlugMirror-<version>.dmg from build/PlugMirror.app
```

`swift run` and Xcode work for quick debug runs, but the UI is English only there and release builds made that way can't find `scrcpy-server`. Use `build.sh` for a real app.

The log is written to `~/Library/Logs/PlugMirror/PlugMirror.log` (cleared at each launch).

## Development launch arguments

In any build, `--open <serial>` opens the device's window once it is online, and `--log-input` logs mouse and key events.

Debug builds (`./scripts/build.sh debug`) also accept:

```bash
APP=build/PlugMirror.app/Contents/MacOS/PlugMirror
$APP --cycle-test <serial> <n>           # open and close the window n times, then quit
$APP --record-test <serial> <seconds> <scale%> <audio 0|1> <out.mp4>   # overwrites out.mp4
$APP --audio-test <serial> <seconds>     # play audio muted and print its status
$APP --open <serial> --record-ui-test <seconds> <scale%> <out.mp4>   # record through the window, save to out.mp4, then quit
```

`--record-ui-test` records the way the Record button does, sharing the mirroring stream when the sizes match. Add `--test-audio` to include audio, `--test-rotate` to rotate the device 2 seconds in, or `--test-skip-reset` to make sharing the stream fail and exercise the fallback to a separate session.

Also, added to any launch, `--input-self-test` (sends a tap, a drag and a scroll when a window connects) and `--click-through` (the first click on an inactive window reaches the device, for UI automation).

## Translations

UI text is written in English in the code and translated in `Support/Localizable.xcstrings`. After changing UI text, run `./scripts/sync-strings.sh`: it adds new strings, marks unused ones stale and lists the ones still to translate. `swift test` fails while a string lacks a Japanese, Simplified or Traditional Chinese translation, or a translation's placeholders don't match.

## Releases

Pushing to the `release` branch runs `.github/workflows/release.yml`: it tests, builds and packages the app, then publishes a GitHub release `v<version>` with the DMG, the version being `CFBundleShortVersionString` in `Support/Info.plist`. If that version is already released, the run only keeps the DMG as an artifact, so bump the version first. The DMG's read-me is `Support/DMG-ReadMe.txt`.

## How it works

PlugMirror pushes `Resources/scrcpy-server` to the device, starts it through adb and reads its video, audio and control sockets directly; it does not use the scrcpy desktop client.

It never asks the server to create a UHID or uinput device: adding an input device changes the device's configuration, which restarts the foreground app on some devices. Mouse input is injected as touch events instead.

## Updating scrcpy-server

The client–server protocol is internal to scrcpy and can change between releases. After replacing `Resources/scrcpy-server`:

- Update `scrcpyServerVersion` in `ServerSession.swift`.
- Check scrcpy's `Streamer.java`, `ControlMessageReader.java`, `DesktopConnection.java` and `Options.java` against `ServerSession.swift` and `Control.swift`.
- Update the version in `README.md`, `Support/Credits.html`, `Resources/scrcpy-server-LICENSE.txt` (and its license text if it changed), and the comments in `Control.swift` and `ProtocolTests.swift`.
