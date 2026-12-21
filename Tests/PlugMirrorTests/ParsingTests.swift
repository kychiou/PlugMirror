import Foundation
import Testing
@testable import PlugMirror

@Suite("adb output parsing")
struct ParsingTests {
    @Test func trackDevicesFramesSplitAcrossReads() {
        let body = "SERIAL\tdevice\n"           // 14 bytes
        let message = "000e" + body
        let parser = TrackParser()
        #expect(parser.feed(Data(message.prefix(6).utf8)).isEmpty)
        #expect(parser.feed(Data(message.dropFirst(6).utf8)) == [body])
    }

    @Test func trackDevicesSeveralFramesInOneRead() {
        let body = "SERIAL\tdevice\n"
        #expect(TrackParser().feed(Data(("0000" + "000e" + body).utf8)) == ["", body])
    }

    @Test func deviceList() {
        let text = """
            0A1B2C3D4E5F6G\tdevice usb:0-2.1 product:bluejay model:Pixel_6a device:bluejay transport_id:7
            XYZ0-00001\tunauthorized usb:0-1.3 transport_id:1
            192.168.1.5:5555\toffline
            emulator-5554\tauthorizing

            """
        let devices = Device.parseList(text)
        #expect(devices.map(\.serial) == ["0A1B2C3D4E5F6G", "XYZ0-00001", "192.168.1.5:5555", "emulator-5554"])
        #expect(devices[0].state == .online)
        #expect(devices[0].model == "Pixel 6a")
        #expect(devices[0].unavailableReason == nil)
        #expect(devices[1].state == .unauthorized)
        #expect(devices[1].model == nil)
        #expect(devices[2].state == .offline)
        #expect(devices[2].isNetwork)
        #expect(!devices[0].isNetwork)
        #expect(devices[3].state == .other("authorizing"))
    }

    @Test func deviceInfoWithoutTouchscreen() {
        let info = DeviceInfo.parse("""
            33
            Physical size: 1920x1080
            config: en-rUS-ldltr-sw540dp-w960dp-h540dp-large-long-notround-lowdr-nowidecg-land-television-notnight-xhdpi-notouch-keysexposed-nokeys-navhidden-nonav-v33
            """)
        #expect(info.sdk == 33)
        #expect(info.longSide == 1920)
        #expect(!info.hasTouchscreen)
        #expect(info.supportsAudio && info.supportsAudioDup)
    }

    @Test func deviceInfoPrefersTheOverrideSize() {
        let info = DeviceInfo.parse("""
            30
            Physical size: 1080x2400
            Override size: 720x1600
            config: en-rUS-ldltr-sw411dp-w411dp-h842dp-normal-long-notround-port-notnight-420dpi-finger-keysexposed-nokeys-navhidden-nonav-v30
            """)
        #expect((info.screenWidth, info.screenHeight) == (720, 1600))
        #expect(info.hasTouchscreen)
        #expect(info.supportsAudio && !info.supportsAudioDup)
    }

    @Test func deviceInfoFromEmptyOutput() {
        let info = DeviceInfo.parse("")
        #expect(info.sdk == 0 && info.longSide == 0)
        #expect(!info.supportsAudio)
    }

    @Test func wlanAddress() {
        let out = "3: wlan0: <BROADCAST,MULTICAST,UP> mtu 1500\n    inet 192.168.1.23/24 brd 192.168.1.255 scope global wlan0\n"
        #expect(DeviceManager.parseIPv4(out) == "192.168.1.23")
        #expect(DeviceManager.parseIPv4("") == nil)
    }

    @Test(arguments: [(2400, 100, 0), (2400, 75, 1800), (2400, 50, 1200), (2400, 25, 600),
                      (1080, 50, 536), (0, 50, 0), (20, 25, 16)])
    func maxSizeIsAMultipleOfEight(longSide: Int, percent: Int, expected: Int) {
        #expect(DeviceSettings.maxSize(longSide: longSide, percent: percent) == expected)
    }
}
