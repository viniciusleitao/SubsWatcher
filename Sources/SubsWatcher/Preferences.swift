import Foundation

/// User preferences, stored in UserDefaults. On first launch they are imported from
/// the Python version's config.json.
enum Preferences {
    private static let folderKey = "watchFolder"
    private static let languagesKey = "subtitleLanguages"
    private static var defaults: UserDefaults { .standard }

    static func migrateIfNeeded() {
        guard defaults.object(forKey: languagesKey) == nil else { return }
        let file = Constants.legacyDirectory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        if let folder = json["watch_folder"] as? String, !folder.isEmpty {
            defaults.set(folder, forKey: folderKey)
        }
        if let langs = json["subtitle_langs"] as? [String], !langs.isEmpty {
            defaults.set(langs, forKey: languagesKey)
        }
        log.notice("Imported preferences from the Python version's config.json.")
    }

    static var watchFolder: URL? {
        get { defaults.string(forKey: folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set { defaults.set(newValue?.path, forKey: folderKey) }
    }

    static var languages: [String] {
        get {
            let stored = (defaults.stringArray(forKey: languagesKey) ?? [])
                .map { Constants.legacyLanguageCodes[$0] ?? $0 }
            return stored.isEmpty ? ["pt-BR", "en"] : stored
        }
        set { defaults.set(newValue, forKey: languagesKey) }
    }
}
