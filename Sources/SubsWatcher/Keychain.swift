import Foundation
import Security

/// Generic-password Keychain items. The app keeps its own items under its bundle ID,
/// created by the app itself so macOS never prompts to read them.
///
/// The Python version stored items under service "subswatcher". Those belong to Python,
/// and reading them from this app makes macOS prompt (sometimes over and over), so they
/// are only read once, with prompts disabled: whatever reads silently is copied over, and
/// anything missing is asked for in the account dialog.
enum Keychain {
    static let service = Constants.bundleID
    static let legacyService = "subswatcher"

    private static func baseQuery(_ account: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func get(_ account: String, service: String = service, allowPrompt: Bool = true) -> String {
        var query = baseQuery(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !allowPrompt {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        }
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound {
                log.notice("Keychain read for \(account, privacy: .public) (\(service, privacy: .public)) failed: \(status)")
            }
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs `body` with Keychain access prompts turned off for this process. This is the
    /// only switch that stops the file-based keychain from prompting about another
    /// app's items; the API is deprecated but still the one that works for them.
    static func withoutPrompts<T>(_ body: () -> T) -> T {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return body()
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let query = baseQuery(account, service: service)
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Subs Watcher (\(account))"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            log.error("Keychain write for \(account, privacy: .public) failed: \(status)")
        }
        return status == errSecSuccess
    }
}

struct Credentials: Sendable, Equatable {
    var apiKey: String
    var username: String
    var password: String

    private static let migratedKey = "migratedLegacyKeychain"

    /// True when the account is only half set up (a username with no password).
    var needsPassword: Bool { !username.isEmpty && password.isEmpty }

    static func load() -> Credentials {
        var creds = Credentials(
            apiKey: Keychain.get("api_key"),
            username: Keychain.get("username"),
            password: Keychain.get("password")
        )
        if creds.apiKey.isEmpty && !UserDefaults.standard.bool(forKey: migratedKey) {
            UserDefaults.standard.set(true, forKey: migratedKey)
            var legacy = Keychain.withoutPrompts {
                Credentials(
                    apiKey: Keychain.get("api_key", service: Keychain.legacyService, allowPrompt: false),
                    username: Keychain.get("username", service: Keychain.legacyService, allowPrompt: false),
                    password: Keychain.get("password", service: Keychain.legacyService, allowPrompt: false)
                )
            }
            // Fill anything the Keychain wouldn't hand over from the Python version's .env.
            let env = legacyEnv()
            if legacy.apiKey.isEmpty { legacy.apiKey = env["OS_API_KEY"] ?? "" }
            if legacy.username.isEmpty { legacy.username = env["OS_USERNAME"] ?? "" }
            if legacy.password.isEmpty { legacy.password = env["OS_PASSWORD"] ?? "" }
            if !legacy.apiKey.isEmpty || !legacy.username.isEmpty {
                legacy.save()
                creds = legacy
                log.notice("Copied credentials from the Python version's Keychain items.")
            }
        }
        return creds
    }

    /// KEY=value lines from the Python version's .env, skipping its placeholder values.
    private static func legacyEnv() -> [String: String] {
        let file = Constants.legacyDirectory.appendingPathComponent(".env")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [:] }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty && !value.hasPrefix("your_") { values[key] = value }
        }
        return values
    }

    func save() {
        Keychain.set(apiKey, for: "api_key")
        Keychain.set(username, for: "username")
        Keychain.set(password, for: "password")
    }
}
