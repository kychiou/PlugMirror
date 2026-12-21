import Foundation

/// Minimal logger: stderr plus ~/Library/Logs/PlugMirror/PlugMirror.log (truncated at launch).
enum Log {
    private static let queue = DispatchQueue(label: "PlugMirror.log")
    private static let handle: FileHandle? = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/PlugMirror", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("PlugMirror.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func info(_ message: @autoclosure () -> String) { write("I", message()) }
    static func error(_ message: @autoclosure () -> String) { write("E", message()) }

    private static func write(_ level: String, _ message: String) {
        let date = Date()
        queue.async {
            let line = "\(formatter.string(from: date)) [\(level)] \(message)\n"
            let data = Data(line.utf8)
            FileHandle.standardError.write(data)
            handle?.write(data)
        }
    }
}
