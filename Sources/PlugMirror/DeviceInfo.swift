import Foundation

/// Facts about a device read before connecting.
struct DeviceInfo {
    var sdk: Int
    /// Current screen size from `wm size` (override size if set), natural orientation.
    var screenWidth: Int
    var screenHeight: Int
    /// From `am get-config`: devices reporting `notouch` (e.g. TV-style devices) hide "rotate".
    var hasTouchscreen: Bool

    var longSide: Int { max(screenWidth, screenHeight) }
    var supportsAudio: Bool { sdk >= 30 }
    var supportsAudioDup: Bool { sdk >= 33 }

    static func load(serial: String) async -> DeviceInfo? {
        let r = await ADB.shared.run(serial: serial,
                                     ["shell", "getprop ro.build.version.sdk; wm size; am get-config"],
                                     timeout: 15)
        guard r.succeeded else {
            Log.error("device info for \(serial) failed: \(r.message)")
            return nil
        }
        let info = parse(r.out)
        Log.info("device info \(serial): sdk=\(info.sdk) size=\(info.screenWidth)x\(info.screenHeight) touch=\(info.hasTouchscreen)")
        return info
    }

    /// Parses the output of `getprop ro.build.version.sdk; wm size; am get-config`.
    static func parse(_ output: String) -> DeviceInfo {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let sdk = lines.first.flatMap { Int($0) } ?? 0
        var physical: (Int, Int)?
        var override: (Int, Int)?
        for line in lines {
            if line.hasPrefix("Physical size:") { physical = parseSize(line) }
            if line.hasPrefix("Override size:") { override = parseSize(line) }
        }
        let size = override ?? physical ?? (0, 0)
        let configLine = lines.first { $0.hasPrefix("config:") } ?? ""
        let hasTouch = !configLine.contains("-notouch")
        return DeviceInfo(sdk: sdk, screenWidth: size.0, screenHeight: size.1, hasTouchscreen: hasTouch)
    }

    private static func parseSize(_ line: String) -> (Int, Int)? {
        guard let value = line.split(separator: ":").last else { return nil }
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }
}

/// Per-device mirroring settings, remembered by serial.
struct DeviceSettings: Codable, Equatable {
    var bitrateMbps = 8
    var resolutionPercent = 100

    static let bitrateOptions = [2, 4, 8, 16, 24]
    static let resolutionOptions = [100, 75, 50, 25]

    private static func key(_ serial: String) -> String { "deviceSettings.\(serial)" }

    static func load(serial: String) -> DeviceSettings {
        guard let data = UserDefaults.standard.data(forKey: key(serial)),
              let s = try? JSONDecoder().decode(DeviceSettings.self, from: data) else { return DeviceSettings() }
        return s
    }

    func save(serial: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: DeviceSettings.key(serial))
        }
    }

    /// Converts a percentage of the device's long side into scrcpy's max_size (0 = native).
    static func maxSize(longSide: Int, percent: Int) -> Int {
        guard percent < 100, longSide > 0 else { return 0 }
        return max(16, longSide * percent / 100 / 8 * 8)
    }
}
