import Foundation

/// The scrcpy-server version bundled in Resources. The protocol is internal to scrcpy
/// and changes between versions: re-check Streamer/ControlMessageReader on upgrade.
let scrcpyServerVersion = "5.1"

/// Why a session ended on its own.
enum SessionEnd {
    /// The device side went away (unplugged, adb restarted, server killed).
    case disconnected
    /// Setup failed; the message is already localized.
    case failed(String)

    var message: String {
        switch self {
        case .disconnected: String(localized: "Lost connection to the device")
        case .failed(let message): message
        }
    }
}

struct MediaPacket {
    let data: Data
    /// Microseconds, device monotonic clock. Meaningless for config packets.
    let pts: Int64
    let isConfig: Bool
    let isKeyFrame: Bool
}

/// What a session streams. PlugMirror runs three kinds; each streams exactly one medium,
/// and only mirroring opens the control socket.
struct ServerOptions {
    private(set) var video = true
    private(set) var audio = false
    private(set) var control = true
    private(set) var videoBitRate = 8_000_000
    /// Long side in pixels, 0 for the native size.
    private(set) var maxSize = 0
    /// Lock the capture orientation to the initial one (recording).
    private(set) var lockOrientation = false
    private(set) var stayAwake = false
    private(set) var showTouches = false
    private(set) var audioDup = false

    private init() {}

    /// The device window: video plus control (touch, keys, clipboard).
    static func mirror(bitRate: Int, maxSize: Int, stayAwake: Bool, showTouches: Bool) -> ServerOptions {
        var o = ServerOptions()
        o.videoBitRate = bitRate
        o.maxSize = maxSize
        o.stayAwake = stayAwake
        o.showTouches = showTouches
        return o
    }

    /// A recording: video only, high bit rate, orientation locked to the one it starts in.
    static func recording(maxSize: Int) -> ServerOptions {
        var o = ServerOptions()
        o.control = false
        o.videoBitRate = 16_000_000
        o.maxSize = maxSize
        o.lockOrientation = true
        return o
    }

    /// Audio only, shared by playback and recording. `dup` (Android 13+) keeps the device playing,
    /// by capturing app playback instead of the whole output; apps that opt out of capture are not heard.
    /// Without it the device is muted while its audio is captured.
    static func audio(dup: Bool) -> ServerOptions {
        var o = ServerOptions()
        o.video = false
        o.audio = true
        o.control = false
        o.audioDup = dup
        return o
    }

    func arguments(scid: String) -> [String] {
        var a = [
            "scid=\(scid)", "log_level=info", "tunnel_forward=true",
            "video=\(video)", "audio=\(audio)", "control=\(control)",
        ]
        if video {
            a += ["video_codec=h264", "video_bit_rate=\(videoBitRate)", "max_size=\(maxSize)"]
            if lockOrientation { a.append("capture_orientation=@") }
        }
        if audio {
            a.append("audio_codec=aac")
            // audio_dup only works with the playback source; the default (output) mutes the device.
            if audioDup { a += ["audio_source=playback", "audio_dup=true"] }
        }
        if control { a.append("clipboard_autosync=false") }
        if stayAwake { a.append("stay_awake=true") }
        if showTouches { a.append("show_touches=true") }
        return a
    }
}

/// One scrcpy-server run on a device: push, forward, launch, connect, read.
/// Callbacks fire on background threads.
final class ServerSession: @unchecked Sendable {
    let serial: String
    let options: ServerOptions
    let label: String

    var onVideoSize: ((Int, Int) -> Void)?
    var onVideoPacket: ((MediaPacket) -> Void)?
    var onAudioPacket: ((MediaPacket) -> Void)?
    /// Called once when the session ends on its own (not after stop()).
    var onClosed: ((SessionEnd) -> Void)?

    private let lock = NSLock()
    private var stopped = false
    private var closeReported = false
    private var process: Process?
    private var localPort: Int?
    private var sockets: [Int32] = []
    private var controlFD: Int32 = -1
    private let controlQueue = DispatchQueue(label: "PlugMirror.control")
    private var serverLog: [String] = []

    init(serial: String, options: ServerOptions, label: String) {
        self.serial = serial
        self.options = options
        self.label = label
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func start() {
        let thread = Thread { [self] in self.run() }
        thread.name = "PlugMirror.session.\(label)"
        thread.start()
    }

    /// Ends the session; no onClosed callback afterwards.
    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let fds = sockets
        sockets = []
        controlFD = -1
        let proc = process
        let port = localPort
        lock.unlock()

        for fd in fds {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if let proc, proc.isRunning { proc.terminate() }
        if let port { removeForward(port) }
        Log.info("[\(label)] stopped")
    }

    /// Sends a control message (no-op without a control socket).
    func send(_ message: Data) {
        controlQueue.async { [self] in
            lock.lock()
            let fd = controlFD
            lock.unlock()
            guard fd >= 0 else { return }
            if !Socket.writeAll(fd, message) {
                Log.error("[\(label)] control write failed")
            }
        }
    }

    // MARK: Setup

    private func run() {
        do {
            try setUp()
        } catch is Socket.ClosedError {
            fail(.disconnected)
        } catch {
            fail(.failed((error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
    }

    private func setUp() throws {
        guard let serverURL = ServerSession.serverURL else {
            throw ADBError(String(localized: "The bundled scrcpy-server is missing"))
        }
        let scid = String(format: "%08x", UInt32.random(in: 0...0x7FFF_FFFF))
        let remotePath = "/data/local/tmp/plugmirror-server-\(scid).jar"

        let push = ADB.shared.runSync(serial: serial, ["push", serverURL.path, remotePath], timeout: 30)
        guard push.succeeded else { throw ADBError(String(localized: "Couldn't push scrcpy-server: \(push.message)")) }
        try checkNotStopped()

        let fwd = ADB.shared.runSync(serial: serial, ["forward", "tcp:0", "localabstract:scrcpy_\(scid)"], timeout: 10)
        guard fwd.succeeded, let port = Int(fwd.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ADBError(String(localized: "Couldn't set up adb forward: \(fwd.message)"))
        }
        // stop() may have run during push/forward, before it could see the port: clean up here.
        lock.lock(); localPort = port; let stoppedBeforeForward = stopped; lock.unlock()
        if stoppedBeforeForward {
            removeForward(port)
            throw StoppedError()
        }

        let args = ["-s", serial, "shell", "CLASSPATH=\(remotePath)", "app_process", "/",
                    "com.genymobile.scrcpy.Server", scrcpyServerVersion] + options.arguments(scid: scid)
        Log.info("[\(label)] adb \(args.joined(separator: " "))")
        let (proc, outPipe, errPipe) = try ADB.shared.launch(args)
        // Likewise for the server: a stop() during launch saw no process to terminate.
        lock.lock(); process = proc; let stoppedBeforeLaunch = stopped; lock.unlock()
        if stoppedBeforeLaunch {
            proc.terminate()
            throw StoppedError()
        }
        for pipe in [outPipe, errPipe] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let data = h.availableData
                if data.isEmpty { h.readabilityHandler = nil; return }
                self?.appendServerLog(String(decoding: data, as: UTF8.self))
            }
        }
        try checkNotStopped()

        // The device-side socket only exists once the server is listening; until then adb
        // accepts the TCP connection and closes it, so retry until the dummy byte arrives.
        // Sockets are accepted in the order video, audio, control; every session streams one medium.
        let mediaFD = try connectFirstSocket(port: port, process: proc)
        if options.control {
            guard let fd = Socket.connectLocal(port: port) else { throw ADBError(String(localized: "Couldn't connect to the control socket")) }
            register(fd)
            lock.lock(); controlFD = fd; lock.unlock()
        }

        let meta = try Socket.readExactly(mediaFD, 64)
        let name = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
        try checkNotStopped()

        let codec = try Socket.readExactly(mediaFD, 4).beUInt32(at: 0)
        if codec == 0 {
            throw ADBError(options.audio
                ? String(localized: "Requires Android 11 or later; on Android 11, unlock the screen first")
                : String(localized: "The device disabled the video stream"))
        }
        if codec == 1 { throw ADBError(String(localized: "scrcpy-server configuration error: \(lastServerLog())")) }
        Log.info("[\(label)] connected to \(name) on port \(port)")

        if options.control {
            let fd = controlFD
            let t = Thread { [self] in self.drainControl(fd) }
            t.name = "PlugMirror.controlReader.\(label)"
            t.start()
        }
        if options.video {
            readVideo(mediaFD)
        } else {
            readAudio(mediaFD)
        }
    }

    private func connectFirstSocket(port: Int, process: Process) throws -> Int32 {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            try checkNotStopped()
            if let fd = Socket.connectLocal(port: port) {
                Socket.setReceiveTimeout(fd, seconds: 2)
                if let byte = try? Socket.readExactly(fd, 1), byte.count == 1 {
                    Socket.setReceiveTimeout(fd, seconds: 0)
                    register(fd)
                    return fd
                }
                close(fd)
            }
            if !process.isRunning {
                throw ADBError(String(localized: "scrcpy-server failed to start: \(lastServerLog())"))
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ADBError(String(localized: "Connection timed out: \(lastServerLog())"))
    }

    private func removeForward(_ port: Int) {
        let serial = self.serial
        DispatchQueue.global().async {
            _ = ADB.shared.runSync(serial: serial, ["forward", "--remove", "tcp:\(port)"], timeout: 5)
        }
    }

    private func register(_ fd: Int32) {
        lock.lock()
        let isStopped = stopped
        if !isStopped { sockets.append(fd) }
        lock.unlock()
        if isStopped { close(fd) }
    }

    private func checkNotStopped() throws {
        if isStopped { throw StoppedError() }
    }

    private struct StoppedError: Error {}

    // MARK: Reading

    private func readVideo(_ fd: Int32) {
        do {
            while true {
                let header = try Socket.readExactly(fd, 12)
                let first = header.beUInt32(at: 0)
                if first & 0x8000_0000 != 0 {
                    let w = Int(header.beUInt32(at: 4)), h = Int(header.beUInt32(at: 8))
                    Log.info("[\(label)] video session \(w)x\(h)")
                    onVideoSize?(w, h)
                    continue
                }
                let packet = try readMediaPacket(fd, header: header)
                onVideoPacket?(packet)
            }
        } catch {
            readFailed(error)
        }
    }

    private func readAudio(_ fd: Int32) {
        do {
            while true {
                let header = try Socket.readExactly(fd, 12)
                let packet = try readMediaPacket(fd, header: header)
                onAudioPacket?(packet)
            }
        } catch {
            readFailed(error)
        }
    }

    private func readMediaPacket(_ fd: Int32, header: Data) throws -> MediaPacket {
        let ptsAndFlags = header.beUInt64(at: 0)
        let length = Int(header.beUInt32(at: 8))
        // Never shown: readFailed() logs it and reports a disconnect.
        guard length > 0, length < 64 << 20 else { throw ADBError("invalid packet length \(length)") }
        let payload = try Socket.readExactly(fd, length)
        let isConfig = ptsAndFlags & (1 << 62) != 0
        let isKey = ptsAndFlags & (1 << 61) != 0
        let pts = Int64(bitPattern: ptsAndFlags & ((1 << 61) - 1))
        return MediaPacket(data: payload, pts: pts, isConfig: isConfig, isKeyFrame: isKey)
    }

    /// Discards device -> client messages (clipboard, acks); the video reader reports the end.
    private func drainControl(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while recv(fd, &buffer, buffer.count, 0) > 0 {}
    }

    /// Any read error while streaming means the device side is gone; the detail is only logged.
    private func readFailed(_ error: Error) {
        if !(error is StoppedError) && !(error is Socket.ClosedError) {
            Log.error("[\(label)] read error: \(error)")
        }
        fail(.disconnected)
    }

    private func fail(_ end: SessionEnd) {
        lock.lock()
        let shouldReport = !stopped && !closeReported
        closeReported = true
        lock.unlock()
        guard shouldReport else { return }
        Log.error("[\(label)] closed: \(end.message)")
        stop()
        onClosed?(end)
    }

    private func appendServerLog(_ text: String) {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        for line in lines { Log.info("[\(label)] server: \(line)") }
        lock.lock()
        serverLog.append(contentsOf: lines)
        if serverLog.count > 50 { serverLog.removeFirst(serverLog.count - 50) }
        lock.unlock()
    }

    private func lastServerLog() -> String {
        lock.lock(); defer { lock.unlock() }
        let relevant = serverLog.filter { $0.contains("ERROR") || $0.contains("Exception") || $0.contains("rror") }
        return (relevant.last ?? serverLog.last) ?? String(localized: "No output from scrcpy-server")
    }

    static var serverURL: URL? {
        if let url = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) { return url }
        #if DEBUG
        // `swift run` during development: Sources/PlugMirror/<file> -> Resources/scrcpy-server.
        // Debug only: #filePath is the absolute source path, which would end up in the shipped binary.
        let dev = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/scrcpy-server")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
        #else
        return nil
        #endif
    }
}

// MARK: - Sockets

enum Socket {
    static func connectLocal(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 { close(fd); return nil }
        return fd
    }

    static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    struct ClosedError: Error {}

    static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            while offset < count {
                let n = recv(fd, base + offset, count - offset, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw ClosedError()
                }
                offset += n
            }
        }
        return data
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
            guard let base = buf.baseAddress else { return true }
            var offset = 0
            while offset < buf.count {
                let n = send(fd, base + offset, buf.count - offset, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }
}

extension Data {
    func beUInt32(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func beUInt64(at offset: Int) -> UInt64 {
        UInt64(beUInt32(at: offset)) << 32 | UInt64(beUInt32(at: offset + 4))
    }
}
