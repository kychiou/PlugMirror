import Foundation
import Observation

struct Device: Identifiable, Equatable {
    enum State: Equatable {
        case online
        case unauthorized
        case offline
        case other(String)
    }

    let serial: String
    var state: State
    var model: String?
    var isNetwork: Bool { serial.contains(":") || serial.hasPrefix("adb-") }

    var id: String { serial }
    var displayName: String { model ?? serial }

    /// Why the device cannot be mirrored, nil when it can.
    var unavailableReason: String? {
        switch state {
        case .online: return nil
        case .unauthorized: return String(localized: "Unauthorized: allow USB debugging on the device")
        case .offline: return String(localized: "Offline: reconnect the cable or click Restart adb")
        case .other(let s): return String(localized: "Unavailable (\(s))")
        }
    }

    static func parseList(_ text: String) -> [Device] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2, !line.hasPrefix("List of devices"), !line.hasPrefix("*") else { return nil }
            let state: State
            switch parts[1] {
            case "device": state = .online
            case "unauthorized": state = .unauthorized
            case "offline": state = .offline
            default: state = .other(parts[1])
            }
            var model: String?
            for p in parts.dropFirst(2) where p.hasPrefix("model:") {
                model = String(p.dropFirst(6)).replacingOccurrences(of: "_", with: " ")
            }
            return Device(serial: parts[0], state: state, model: model)
        }
    }
}

/// Tracks connected devices with `adb track-devices -l` and restarts the adb server on request.
@MainActor
@Observable
final class DeviceManager {
    static let shared = DeviceManager()
    static let devicesChanged = Notification.Name("PlugMirror.devicesChanged")

    private(set) var devices: [Device] = []
    private(set) var adbPath: String?
    private(set) var isRestarting = false
    private(set) var lastError: String?
    var wifiMessage: String?
    private(set) var wifiBusy = false

    @ObservationIgnored private var trackProcess: Process?
    @ObservationIgnored private var trackGeneration = 0
    @ObservationIgnored private var modelCache: [String: String] = [:]

    func start() {
        adbPath = ADB.shared.path
        guard adbPath != nil else {
            lastError = String(localized: "adb wasn't found. Install Android SDK Platform-Tools or choose the adb location manually.")
            devices = []
            return
        }
        lastError = nil
        startTracking()
    }

    func device(_ serial: String) -> Device? {
        devices.first { $0.serial == serial }
    }

    func isOnline(_ serial: String) -> Bool {
        device(serial)?.state == .online
    }

    func setADBPath(_ path: String?) {
        ADB.shared.setCustomPath(path)
        stopTracking()
        start()
    }

    // MARK: Tracking

    private func startTracking() {
        stopTracking()
        trackGeneration += 1
        let generation = trackGeneration
        do {
            let (process, outPipe, _) = try ADB.shared.launch(["track-devices", "-l"])
            trackProcess = process
            let parser = TrackParser()
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    Task { @MainActor in self?.trackingEnded(generation) }
                    return
                }
                let lists = parser.feed(data)
                guard !lists.isEmpty else { return }
                Task { @MainActor in self?.apply(lists.last!, generation: generation) }
            }
        } catch {
            lastError = String(localized: "Couldn't run adb: \(error.localizedDescription)")
            scheduleRetry(generation)
        }
    }

    private func stopTracking() {
        trackGeneration += 1
        if let p = trackProcess, p.isRunning { p.terminate() }
        trackProcess = nil
    }

    private func trackingEnded(_ generation: Int) {
        guard generation == trackGeneration, !isRestarting else { return }
        Log.info("track-devices ended; restarting")
        scheduleRetry(generation)
    }

    private func scheduleRetry(_ generation: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard generation == self.trackGeneration, !self.isRestarting else { return }
            self.startTracking()
        }
    }

    private func apply(_ text: String, generation: Int) {
        guard generation == trackGeneration else { return }
        var list = Device.parseList(text)
        for i in list.indices {
            if let m = list[i].model { modelCache[list[i].serial] = m } else { list[i].model = modelCache[list[i].serial] }
        }
        list.sort { ($0.isNetwork ? 1 : 0, $0.displayName.lowercased()) < ($1.isNetwork ? 1 : 0, $1.displayName.lowercased()) }
        if list != devices {
            devices = list
            Log.info("devices: \(list.map { "\($0.serial)=\($0.state)" }.joined(separator: ", "))")
            NotificationCenter.default.post(name: DeviceManager.devicesChanged, object: self)
        }
        lastError = nil
    }

    // MARK: Restart adb

    /// `adb kill-server` then `adb start-server`; kills stray adb processes only if
    /// kill-server does not respond. All forwards disappear, so open windows reconnect.
    func restartADB() {
        guard !isRestarting else { return }
        isRestarting = true
        stopTracking()
        devices = []
        NotificationCenter.default.post(name: DeviceManager.devicesChanged, object: self)
        Task {
            let kill = await ADB.shared.run(["kill-server"], timeout: 8)
            if kill.timedOut {
                Log.error("adb kill-server timed out; killing adb processes")
                await DeviceManager.killStrayADB()
            }
            let start = await ADB.shared.run(["start-server"], timeout: 20)
            if !start.succeeded {
                lastError = String(localized: "adb start-server failed: \(start.message)")
            }
            isRestarting = false
            startTracking()
        }
    }

    // MARK: Wi-Fi

    /// `adb tcpip 5555` restarts adbd on the device, so its USB connection drops briefly.
    func connectWiFi(_ device: Device) {
        guard !wifiBusy else { return }
        wifiBusy = true
        wifiMessage = String(localized: "\(device.displayName): Getting IP address…")
        Task {
            defer { wifiBusy = false }
            let ipResult = await ADB.shared.run(serial: device.serial, ["shell", "ip -f inet addr show wlan0"], timeout: 10)
            guard let ip = DeviceManager.parseIPv4(ipResult.out) else {
                wifiMessage = String(localized: "\(device.displayName): Not connected to Wi-Fi")
                return
            }
            wifiMessage = String(localized: "\(device.displayName): Switching to TCP mode (the USB connection will drop briefly)…")
            let tcpip = await ADB.shared.run(serial: device.serial, ["tcpip", "5555"], timeout: 15)
            guard tcpip.succeeded else {
                wifiMessage = String(localized: "\(device.displayName): adb tcpip failed: \(tcpip.message)")
                return
            }
            let address = "\(ip):5555"
            wifiMessage = String(localized: "\(device.displayName): Connecting to \(address)…")
            var last = ""
            for _ in 0..<5 {
                try? await Task.sleep(for: .seconds(2))
                let r = await ADB.shared.run(["connect", address], timeout: 10)
                last = r.message
                if r.out.contains("connected to") {
                    wifiMessage = String(localized: "\(device.displayName): Connected over Wi-Fi (\(address))")
                    return
                }
            }
            wifiMessage = String(localized: "\(device.displayName): Wi-Fi connection failed: \(last)")
        }
    }

    func disconnectWiFi(_ device: Device) {
        Task {
            let r = await ADB.shared.run(["disconnect", device.serial], timeout: 10)
            wifiMessage = r.succeeded ? String(localized: "Disconnected \(device.serial)")
                                      : String(localized: "Couldn't disconnect: \(r.message)")
        }
    }

    nonisolated static func parseIPv4(_ text: String) -> String? {
        guard let range = text.range(of: #"inet (\d+\.\d+\.\d+\.\d+)"#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst(5))
    }

    nonisolated private static func killStrayADB() async {
        guard let adb = ADB.shared.path else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-9", "-f", adb]
        try? p.run()
        p.waitUntilExit()
    }
}

/// Parses the `track-devices` stream: 4 hex digits of length, then the device list.
final class TrackParser: @unchecked Sendable {
    private var buffer = Data()

    func feed(_ data: Data) -> [String] {
        buffer.append(data)
        var lists: [String] = []
        while buffer.count >= 4 {
            let lenStr = String(decoding: buffer.prefix(4), as: UTF8.self)
            guard let len = Int(lenStr, radix: 16) else {
                buffer.removeAll()
                break
            }
            guard buffer.count >= 4 + len else { break }
            let payload = buffer.subdata(in: buffer.startIndex + 4 ..< buffer.startIndex + 4 + len)
            lists.append(String(decoding: payload, as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex ..< buffer.startIndex + 4 + len)
        }
        return lists
    }
}
