import Foundation
import Testing

/// The languages Unsung follows the system in. Missing words would show up in English, and a wrong placeholder can crash.
struct TranslationTests {
    private struct Catalog: Decodable {
        struct Entry: Decodable { var shouldTranslate: Bool?; var localizations: [String: Localization]? }
        struct Localization: Decodable { var stringUnit: Unit? }
        struct Unit: Decodable { var value: String }
        var strings: [String: Entry]
    }

    private func catalog(_ name: String) throws -> Catalog {
        let resources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Resources")
        return try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: resources.appending(path: "\(name).xcstrings")))
    }

    private func placeholders(_ text: String) -> [String] { text.matches(of: /%(?:\.\d+)?(?:lld|d|f|@|%)/).map { String($0.0) } }

    @Test(arguments: ["zh-Hans", "zh-Hant"])
    func everythingIsTranslated(into language: String) throws {
        for (key, entry) in try catalog("Localizable").strings where entry.shouldTranslate != false {
            let text = try #require(entry.localizations?[language]?.stringUnit?.value, "“\(key)” has no \(language)")
            #expect(placeholders(text) == placeholders(key))
        }
        for (key, entry) in try catalog("InfoPlist").strings {
            #expect(entry.localizations?[language]?.stringUnit != nil, "\(key) has no \(language)")
        }
    }

    /// Saved songs are found again by name, whatever language Unsung is in.
    @Test func savedFilesKeepTheirEnglishNames() {
        #expect(Preset.builtIn.map(\.title) == ["Original", "Instrumental", "Karaoke", "A Cappella", "Rhythm"])
    }
}
