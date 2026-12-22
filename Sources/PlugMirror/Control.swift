import Foundation

/// scrcpy control messages (client -> device), big-endian, matching
/// server/.../control/ControlMessageReader.java of scrcpy 5.1.
/// Types 12–14 (UHID) are deliberately absent: they create virtual input devices,
/// which changes the device configuration and relaunches activities.
enum Control {
    enum Action: UInt8 {
        case down = 0, up = 1, move = 2
    }

    /// Generic finger: injected as a touchscreen event, no input device is registered.
    static let fingerPointer: Int64 = -2
    /// Second finger for pinch-to-zoom.
    static let virtualFingerPointer: Int64 = -3

    static let buttonPrimary: UInt32 = 1

    enum Keycode {
        static let home: Int32 = 3
        static let back: Int32 = 4
        static let dpadUp: Int32 = 19
        static let dpadDown: Int32 = 20
        static let dpadLeft: Int32 = 21
        static let dpadRight: Int32 = 22
        static let power: Int32 = 26
        static let tab: Int32 = 61
        static let enter: Int32 = 66
        static let del: Int32 = 67
        static let pageUp: Int32 = 92
        static let pageDown: Int32 = 93
        static let escape: Int32 = 111
        static let forwardDel: Int32 = 112
        static let moveHome: Int32 = 122
        static let moveEnd: Int32 = 123
        static let appSwitch: Int32 = 187
    }

    static func key(_ action: Action, keycode: Int32, repeatCount: Int32 = 0, metaState: Int32 = 0) -> Data {
        var w = Writer(type: 0)
        w.u8(action.rawValue)
        w.i32(keycode)
        w.i32(repeatCount)
        w.i32(metaState)
        return w.data
    }

    static func text(_ string: String) -> Data {
        var w = Writer(type: 1)
        w.string(string, maxBytes: 300)
        return w.data
    }

    static func touch(_ action: Action, pointer: Int64, x: Int, y: Int, width: Int, height: Int,
                      pressure: Float, actionButton: UInt32, buttons: UInt32) -> Data {
        var w = Writer(type: 2)
        w.u8(action.rawValue)
        w.i64(pointer)
        w.position(x: x, y: y, width: width, height: height)
        w.u16(pressure >= 1 ? 0xFFFF : UInt16(max(0, pressure) * 65536))
        w.u32(actionButton)
        w.u32(buttons)
        return w.data
    }

    /// hScroll / vScroll are in [-16, 16].
    static func scroll(x: Int, y: Int, width: Int, height: Int, hScroll: Float, vScroll: Float) -> Data {
        var w = Writer(type: 3)
        w.position(x: x, y: y, width: width, height: height)
        w.u16(UInt16(bitPattern: i16fp(hScroll / 16)))
        w.u16(UInt16(bitPattern: i16fp(vScroll / 16)))
        w.u32(0)
        return w.data
    }

    /// BACK, or wake the screen when it is off.
    static func backOrScreenOn(_ action: Action) -> Data {
        var w = Writer(type: 4)
        w.u8(action.rawValue)
        return w.data
    }

    static func setClipboard(_ text: String, paste: Bool) -> Data {
        var w = Writer(type: 9)
        w.i64(0) // sequence 0: no acknowledgement requested
        w.u8(paste ? 1 : 0)
        w.string(text, maxBytes: (1 << 18) - 14)
        return w.data
    }

    static func setDisplayPower(on: Bool) -> Data {
        var w = Writer(type: 10)
        w.u8(on ? 1 : 0)
        return w.data
    }

    static func rotateDevice() -> Data {
        Writer(type: 11).data
    }

    /// Restarts the video encoder: the stream goes on with a new session packet, codec config and key frame.
    static func resetVideo() -> Data {
        Writer(type: 17).data
    }

    private static func i16fp(_ value: Float) -> Int16 {
        let v = min(max(value, -1), 1)
        if v >= 1 { return 0x7FFF }
        return Int16(v * 32768)
    }

    private struct Writer {
        var data = Data()
        init(type: UInt8) { data.append(type) }
        mutating func u8(_ v: UInt8) { data.append(v) }
        mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
        mutating func u32(_ v: UInt32) { for s in stride(from: 24, through: 0, by: -8) { data.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
        mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
        mutating func i64(_ v: Int64) {
            let u = UInt64(bitPattern: v)
            for s in stride(from: 56, through: 0, by: -8) { data.append(UInt8((u >> UInt64(s)) & 0xFF)) }
        }
        mutating func position(x: Int, y: Int, width: Int, height: Int) {
            i32(Int32(x)); i32(Int32(y)); u16(UInt16(clamping: width)); u16(UInt16(clamping: height))
        }
        mutating func string(_ s: String, maxBytes: Int) {
            var bytes = Array(s.utf8)
            if bytes.count > maxBytes {
                // Do not cut a UTF-8 sequence in half.
                var end = maxBytes
                while end > 0 && (bytes[end] & 0xC0) == 0x80 { end -= 1 }
                bytes = Array(bytes[..<end])
            }
            u32(UInt32(bytes.count))
            data.append(contentsOf: bytes)
        }
    }
}
