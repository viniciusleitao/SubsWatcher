import Foundation

/// User preferences, stored in UserDefaults. On first launch they are imported from
/// the Python version's config.json.
enum Preferences {
    /// Single folder, used before more than one could be watched. Only read to migrate it.
    private static let folderKey = "watchFolder"
    private static let foldersKey = "watchFolders"
    private static let languagesKey = "subtitleLanguages"
    private static var defaults: UserDefaults { .standard }

    static func migrateIfNeeded() {
        importPythonConfig()
        if defaults.object(forKey: foldersKey) == nil, let folder = defaults.string(forKey: folderKey) {
            // The old key stays, so an older build still finds its folder.
            defaults.set([folder], forKey: foldersKey)
        }
    }

    private static func importPythonConfig() {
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

    static var watchFolders: [URL] {
        get { (defaults.stringArray(forKey: foldersKey) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set { defaults.set(newValue.map(\.path), forKey: foldersKey) }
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
