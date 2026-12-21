import Foundation

struct ADBError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ProcessResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool

    var out: String { String(decoding: stdout, as: UTF8.self) }
    var err: String { String(decoding: stderr, as: UTF8.self) }
    var succeeded: Bool { status == 0 && !timedOut }
    /// stderr if present, otherwise stdout, trimmed — what to show the user on failure.
    var message: String {
        let e = err.trimmingCharacters(in: .whitespacesAndNewlines)
        return e.isEmpty ? out.trimmingCharacters(in: .whitespacesAndNewlines) : e
    }
}

/// Locates and runs the adb binary. Apps opened from Finder do not inherit the
/// terminal PATH, so well-known locations are searched and a manual path is allowed.
final class ADB: @unchecked Sendable {
    static let shared = ADB()
    static let customPathKey = "adbCustomPath"

    private let lock = NSLock()
    private var cachedPath: String?

    static var candidatePaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths: [String] = []
        if let custom = UserDefaults.standard.string(forKey: customPathKey), !custom.isEmpty {
            paths.append(custom)
        }
        let env = ProcessInfo.processInfo.environment
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let sdk = env[key] { paths.append(sdk + "/platform-tools/adb") }
        }
        paths += [
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        if let pathVar = env["PATH"] {
            paths += pathVar.split(separator: ":").map { "\($0)/adb" }
        }
        return paths
    }

    /// The adb path in use, or nil when none was found.
    var path: String? {
        lock.lock(); defer { lock.unlock() }
        if let p = cachedPath, FileManager.default.isExecutableFile(atPath: p) { return p }
        cachedPath = ADB.candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
        return cachedPath
    }

    func setCustomPath(_ path: String?) {
        UserDefaults.standard.set(path, forKey: ADB.customPathKey)
        lock.lock(); cachedPath = nil; lock.unlock()
    }

    // MARK: Running commands

    /// Runs adb and collects its output. Blocking; call from a background thread.
    /// Output is gathered with readability handlers instead of reading to EOF, because
    /// an adb server spawned by the command may inherit the pipes and keep them open.
    func runSync(_ args: [String], timeout: TimeInterval = 30) -> ProcessResult {
        guard let adb = path else {
            return ProcessResult(status: -1, stdout: Data(), stderr: Data(String(localized: "adb not found").utf8), timedOut: false)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let collector = OutputCollector()
        outPipe.fileHandleForReading.readabilityHandler = { h in collector.append(h.availableData, err: false) }
        errPipe.fileHandleForReading.readabilityHandler = { h in collector.append(h.availableData, err: true) }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ProcessResult(status: -1, stdout: Data(), stderr: Data(String(localized: "Couldn't run adb: \(error.localizedDescription)").utf8), timedOut: false)
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        // Let the handlers drain whatever is left, without waiting for EOF forever.
        collector.waitForEOF(timeout: 0.5)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let (out, err) = collector.result
        return ProcessResult(status: timedOut ? -9 : process.terminationStatus,
                             stdout: out, stderr: err, timedOut: timedOut)
    }

    func run(_ args: [String], timeout: TimeInterval = 30) async -> ProcessResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: self.runSync(args, timeout: timeout))
            }
        }
    }

    /// Starts a long-running adb process; the caller reads its pipes.
    func launch(_ args: [String]) throws -> (Process, Pipe, Pipe) {
        guard let adb = path else { throw ADBError(String(localized: "adb not found")) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        return (process, outPipe, errPipe)
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    private var eofCount = 0
    private let eof = DispatchSemaphore(value: 0)

    func append(_ data: Data, err isErr: Bool) {
        lock.lock()
        if data.isEmpty {
            eofCount += 1
            lock.unlock()
            eof.signal()
            return
        }
        if isErr { err.append(data) } else { out.append(data) }
        lock.unlock()
    }

    func waitForEOF(timeout: TimeInterval) {
        let deadline = DispatchTime.now() + timeout
        for _ in 0..<2 {
            if eof.wait(timeout: deadline) == .timedOut { return }
        }
    }

    var result: (Data, Data) {
        lock.lock(); defer { lock.unlock() }
        return (out, err)
    }
}

extension ADB {
    /// Convenience for `adb -s <serial> ...`.
    func run(serial: String, _ args: [String], timeout: TimeInterval = 30) async -> ProcessResult {
        await run(["-s", serial] + args, timeout: timeout)
    }

    func runSync(serial: String, _ args: [String], timeout: TimeInterval = 30) -> ProcessResult {
        runSync(["-s", serial] + args, timeout: timeout)
    }
}
