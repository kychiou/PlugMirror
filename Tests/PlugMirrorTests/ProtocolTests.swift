import Foundation
import Testing
@testable import PlugMirror

/// Byte layouts must match scrcpy 5.1's ControlMessageReader.java.
@Suite("Control messages")
struct ControlTests {
    @Test func touchIsInjectedAsTheGenericFinger() {
        // -2 is a touchscreen event with no input device registered: anything else
        // risks a configuration change that relaunches the foreground activity.
        #expect(Control.fingerPointer == -2)
        #expect(Control.virtualFingerPointer == -3)
    }

    @Test func touchLayout() {
        let m = Control.touch(.down, pointer: Control.fingerPointer, x: 100, y: 200, width: 1080, height: 2400,
                              pressure: 1, actionButton: Control.buttonPrimary, buttons: Control.buttonPrimary)
        #expect(Array(m) == [2, 0,
                             0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
                             0, 0, 0, 100, 0, 0, 0, 200, 0x04, 0x38, 0x09, 0x60,
                             0xFF, 0xFF,
                             0, 0, 0, 1,
                             0, 0, 0, 1])
        let up = Control.touch(.up, pointer: Control.fingerPointer, x: 0, y: 0, width: 1080, height: 2400,
                               pressure: 0, actionButton: Control.buttonPrimary, buttons: 0)
        #expect(up.count == 32)
        #expect(Array(up[22...23]) == [0, 0])
    }

    @Test func keyLayout() {
        let m = Control.key(.up, keycode: Control.Keycode.back, repeatCount: 1, metaState: 0x41)
        #expect(Array(m) == [0, 1, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 0x41])
    }

    @Test func scrollLayoutAndClamping() {
        let m = Control.scroll(x: 10, y: 20, width: 1080, height: 2400, hScroll: 0, vScroll: 16)
        #expect(Array(m) == [3, 0, 0, 0, 10, 0, 0, 0, 20, 0x04, 0x38, 0x09, 0x60,
                             0, 0, 0x7F, 0xFF, 0, 0, 0, 0])
        let down = Control.scroll(x: 0, y: 0, width: 1, height: 1, hScroll: 0, vScroll: -16)
        #expect(Array(down[15...16]) == [0x80, 0x00])
        let huge = Control.scroll(x: 0, y: 0, width: 1, height: 1, hScroll: 500, vScroll: 0)
        #expect(Array(huge[13...14]) == [0x7F, 0xFF])
    }

    @Test func textIsLengthPrefixedUTF8() {
        #expect(Array(Control.text("hi")) == [1, 0, 0, 0, 2, 0x68, 0x69])
    }

    @Test func longTextIsCutOnACharacterBoundary() {
        // 299 ASCII bytes + "é" (2 bytes) exceeds the 300-byte limit; the "é" must not be split.
        let m = Control.text(String(repeating: "a", count: 299) + "é")
        #expect(Array(m[1...4]) == [0, 0, 0x01, 0x2B])   // 299
        #expect(m.count == 1 + 4 + 299)
    }

    @Test func clipboardAsksForNoAcknowledgement() {
        let m = Control.setClipboard("ok", paste: true)
        #expect(Array(m) == [9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0x6F, 0x6B])
    }

    @Test func smallMessages() {
        #expect(Array(Control.backOrScreenOn(.down)) == [4, 0])
        #expect(Array(Control.setDisplayPower(on: false)) == [10, 0])
        #expect(Array(Control.rotateDevice()) == [11])
        #expect(Array(Control.resetVideo()) == [17])
    }

    @Test func noMessageCreatesAVirtualInputDevice() {
        // Types 12–14 (UHID create / input / destroy) are what register a virtual device.
        let all = [
            Control.key(.down, keycode: Control.Keycode.home),
            Control.text("x"),
            Control.touch(.move, pointer: Control.virtualFingerPointer, x: 1, y: 1, width: 2, height: 2,
                          pressure: 1, actionButton: 0, buttons: 1),
            Control.scroll(x: 0, y: 0, width: 1, height: 1, hScroll: 1, vScroll: 1),
            Control.backOrScreenOn(.up),
            Control.setClipboard("x", paste: false),
            Control.setDisplayPower(on: true),
            Control.rotateDevice(),
            Control.resetVideo(),
        ]
        for message in all {
            #expect(!(12...14).contains(message[0]))
        }
    }
}

@Suite("Server options")
struct ServerOptionsTests {
    @Test func mirrorStreamsVideoAndTakesControl() {
        let a = ServerOptions.mirror(bitRate: 8_000_000, maxSize: 1800, stayAwake: true, showTouches: false)
            .arguments(scid: "0000abcd")
        for expected in ["scid=0000abcd", "tunnel_forward=true", "video=true", "audio=false", "control=true",
                         "video_codec=h264", "video_bit_rate=8000000", "max_size=1800",
                         "clipboard_autosync=false", "stay_awake=true"] {
            #expect(a.contains(expected), "missing \(expected)")
        }
        #expect(!a.contains("show_touches=true"))
        #expect(!a.contains("capture_orientation=@"))
        #expect(!a.contains { $0.hasPrefix("audio_") })
    }

    @Test func recordingIsVideoOnlyWithLockedOrientation() {
        let a = ServerOptions.recording(maxSize: 0).arguments(scid: "1")
        for expected in ["video=true", "audio=false", "control=false", "video_bit_rate=16000000",
                         "max_size=0", "capture_orientation=@"] {
            #expect(a.contains(expected), "missing \(expected)")
        }
        #expect(!a.contains("clipboard_autosync=false"))
    }

    @Test func audioIsAudioOnly() {
        let dup = ServerOptions.audio(dup: true).arguments(scid: "1")
        for expected in ["video=false", "audio=true", "control=false", "audio_codec=aac",
                         "audio_source=playback", "audio_dup=true"] {
            #expect(dup.contains(expected), "missing \(expected)")
        }
        #expect(!dup.contains { $0.hasPrefix("video_") })
        let muted = ServerOptions.audio(dup: false).arguments(scid: "1")
        #expect(!muted.contains { $0.hasPrefix("audio_dup") || $0.hasPrefix("audio_source") })
    }
}

@Suite("H.264")
struct H264Tests {
    @Test func splitsOnThreeAndFourByteStartCodes() {
        let stream = Data([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 4, 5])
        #expect(H264SampleBuilder.splitAnnexB(stream) == [Data([0x67, 1, 2]), Data([0x68, 3]), Data([0x65, 4, 5])])
    }

    @Test func packetWithoutStartCodeIsOneUnit() {
        #expect(H264SampleBuilder.splitAnnexB(Data([0x41, 1])) == [Data([0x41, 1])])
    }
}
