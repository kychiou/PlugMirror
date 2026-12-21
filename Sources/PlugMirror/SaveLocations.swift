import AppKit
import UniformTypeIdentifiers

/// Remembers the last folder used for screenshots and recordings (separately, across launches).
enum SaveLocations {
    enum Kind: String {
        case screenshot, recording
    }

    private static func key(_ kind: Kind) -> String { "lastSaveDirectory.\(kind.rawValue)" }

    static func directory(_ kind: Kind) -> URL {
        if let path = UserDefaults.standard.string(forKey: key(kind)) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    static func remember(_ kind: Kind, savedFile: URL) {
        UserDefaults.standard.set(savedFile.deletingLastPathComponent().path, forKey: key(kind))
    }

    /// `Model_date_time`, e.g. `Pixel_8_20250101_120000.png`.
    static func defaultName(model: String, date: Date, ext: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let safeModel = model
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return "\(safeModel)_\(f.string(from: date)).\(ext)"
    }

    static func makeSavePanel(kind: Kind, name: String, type: UTType) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        panel.directoryURL = directory(kind)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        return panel
    }
}
