import Foundation
import Testing

/// A translation whose placeholders differ from its key prints garbage or crashes at runtime.
@Suite("String Catalog")
struct LocalizationTests {
    static let languages = ["ja", "zh-Hans", "zh-Hant"]

    @Test func everyStringIsTranslatedWithTheSamePlaceholders() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/Localizable.xcstrings")
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        #expect(strings.count > 100)

        for (key, entry) in strings where entry["extractionState"] as? String != "stale" {
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            let english = localizations["en"].map(Self.values) ?? [key]
            let expected = Self.placeholders(english[0])
            for value in english {
                #expect(Self.placeholders(value) == expected, "en: \(key)")
            }
            for language in Self.languages {
                let values = localizations[language].map(Self.values) ?? []
                #expect(!values.isEmpty, "\(language) missing: \(key)")
                for value in values {
                    #expect(!value.isEmpty, "\(language) empty: \(key)")
                    #expect(Self.placeholders(value) == expected, "\(language) placeholders differ: \(key) -> \(value)")
                }
            }
        }
    }

    /// The format specifier types, in sorted order (positional arguments may be reordered).
    static func placeholders(_ format: String) -> [String] {
        let text = format.replacingOccurrences(of: "%%", with: "")
        let regex = try! NSRegularExpression(pattern: #"%(?:\d+\$)?(@|lld|ld|d|lf|f)"#)
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { String(text[Range($0.range(at: 1), in: text)!]) }.sorted()
    }

    /// The string, or every plural variant of it.
    static func values(_ localization: Any) -> [String] {
        guard let loc = localization as? [String: Any] else { return [] }
        if let unit = loc["stringUnit"] as? [String: Any], let value = unit["value"] as? String { return [value] }
        let plural = (loc["variations"] as? [String: Any])?["plural"] as? [String: Any] ?? [:]
        return plural.values.compactMap { (($0 as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
    }
}
