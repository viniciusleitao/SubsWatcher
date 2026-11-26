import AppKit
import Observation
import ServiceManagement

/// App state and the subtitle pipeline. Everything here runs on the main actor;
/// network calls suspend on the client actor, so the UI never blocks and no locks are needed.
@MainActor
@Observable
final class AppModel {
    private(set) var watchFolder: URL?
    private(set) var languages: [String]
    private(set) var quotaRemaining: Int?
    private(set) var retryQueue: [URL] = []
    private(set) var currentFile: String?
    private(set) var isConfigured: Bool
    private(set) var launchAtLogin: Bool

    @ObservationIgnored private var credentials: Credentials
    @ObservationIgnored private let client: OpenSubtitlesClient
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var queued: Set<URL> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var settling: Set<URL> = []
    /// UTC day (yyyy-MM-dd) on which OpenSubtitles said the daily quota was used up.
    @ObservationIgnored private var quotaExceededDay: String?

    init() {
        Preferences.migrateIfNeeded()
        watchFolder = Preferences.watchFolder
        languages = Preferences.languages
        credentials = Credentials.load()
        isConfigured = !credentials.apiKey.isEmpty
        launchAtLogin = SMAppService.mainApp.status == .enabled
        client = OpenSubtitlesClient(credentials: credentials)
        Task { await start() }
    }

    private func start() async {
        Notifier.shared.setUp()
        if !isConfigured || credentials.needsPassword {
            log.notice("OpenSubtitles account incomplete — asking for it.")
            editAccount()
        }
        await client.login()
        if let folder = watchFolder, Self.isDirectory(folder) {
            startWatching(folder)
        } else {
            chooseFolder()
        }
    }

    // MARK: Derived UI state

    var quotaWarning: String? {
        guard let remaining = quotaRemaining, remaining < Constants.quotaWarnThreshold else { return nil }
        return "⚠ \(remaining) downloads left today"
    }

    var statusTitle: String {
        guard isConfigured else { return "Not set up — add your OpenSubtitles API key" }
        guard let folder = watchFolder else { return "Not watching any folder" }
        let path = (folder.path as NSString).abbreviatingWithTildeInPath
        let label = path.count <= 45 ? path : "…" + path.suffix(42)
        return "Watching: \(label)"
    }

    // MARK: Menu actions

    func chooseFolder() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Watch"
        panel.message = "Select folder to watch for new videos:"
        panel.directoryURL = watchFolder
        guard panel.runModal() == .OK, let url = panel.url else {
            log.notice("Folder picker cancelled.")
            return
        }
        watchFolder = url
        Preferences.watchFolder = url
        startWatching(url)
    }

    func isLanguageOn(_ lang: String) -> Bool { languages.contains(lang) }

    func setLanguage(_ lang: String, on: Bool) {
        if on {
            languages = Constants.availableLanguages.filter { languages.contains($0) || $0 == lang }
        } else {
            guard languages.count > 1 else {
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "At least one language must remain selected."
                alert.runModal()
                return
            }
            languages.removeAll { $0 == lang }
        }
        Preferences.languages = languages
        log.notice("Languages updated: \(self.languages.joined(separator: ", "), privacy: .public)")
    }

    func scan() {
        guard let folder = watchFolder, Self.isDirectory(folder) else { return }
        log.notice("Scanning existing files in: \(folder.path, privacy: .public)")
        Task {
            let found = await Task.detached { Self.findVideosWithoutSubtitles(in: folder) }.value
            if found.isEmpty { log.notice("No videos without subtitles found.") }
            found.forEach(enqueue)
        }
    }

    func retryFailed() {
        let items = retryQueue
        retryQueue = []
        quotaExceededDay = nil
        items.filter { FileManager.default.fileExists(atPath: $0.path) }.forEach(enqueue)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("Launch at login change failed: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func editAccount() {
        NSApp.activate()
        let keyField = NSTextField(string: credentials.apiKey)
        let userField = NSTextField(string: credentials.username)
        let passField = NSSecureTextField(string: credentials.password)
        keyField.placeholderString = "Required"
        userField.placeholderString = "Optional"
        passField.placeholderString = "Optional"
        for field in [keyField, userField, passField] {
            field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        }
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "API key:"), keyField],
            [NSTextField(labelWithString: "Username:"), userField],
            [NSTextField(labelWithString: "Password:"), passField],
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing

        let alert = NSAlert()
        alert.messageText = "OpenSubtitles Account"
        alert.informativeText = "Get an API key at opensubtitles.com/consumers. Without a username and password you're limited to 20 downloads a day."
        alert.accessoryView = grid
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        // Size the grid only once it lives in the alert's window: the alert
        // restyles its controls (taller fields on recent macOS), so a size
        // measured beforehand is too short and the rows overlap.
        grid.layoutSubtreeIfNeeded()
        grid.setFrameSize(grid.fittingSize)
        alert.layout()
        alert.window.initialFirstResponder = keyField
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let updated = Credentials(
            apiKey: keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            username: userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            password: passField.stringValue
        )
        guard updated != credentials else { return }
        updated.save()
        credentials = updated
        isConfigured = !updated.apiKey.isEmpty
        Task {
            await client.update(credentials: updated)
            await client.login()
        }
    }

    // MARK: Watching

    private func startWatching(_ folder: URL) {
        watcher?.stop()
        let watcher = FolderWatcher(path: folder.path) { [weak self] urls in
            urls.forEach { self?.fileAppeared($0) }
        }
        watcher.start()
        self.watcher = watcher
        log.notice("Watching \(folder.path, privacy: .public)")
        scan()
    }

    /// New files may still be downloading or copying, so wait until the size stops changing.
    private func fileAppeared(_ url: URL) {
        let url = url.standardizedFileURL
        guard Constants.isVideo(url), !queued.contains(url), settling.insert(url).inserted else { return }
        log.notice("Detected: \(url.lastPathComponent, privacy: .public)")
        Task {
            defer { settling.remove(url) }
            var lastSize: UInt64?
            for _ in 0..<Constants.settleMaxPolls {
                try? await Task.sleep(for: Constants.settleInterval)
                guard let size = Self.fileSize(url) else { return }  // gone (renamed away or deleted)
                if size > 0, size == lastSize {
                    enqueue(url)
                    return
                }
                lastSize = size
            }
            log.warning("Gave up waiting for \(url.lastPathComponent, privacy: .public) to finish writing.")
        }
    }

    // MARK: Processing queue (one video at a time)

    private func enqueue(_ url: URL) {
        let url = url.standardizedFileURL
        guard queued.insert(url).inserted else { return }
        queue.append(url)
        if worker == nil {
            worker = Task { await drainQueue() }
        }
    }

    private func drainQueue() async {
        while !queue.isEmpty {
            let url = queue.removeFirst()
            currentFile = url.lastPathComponent
            await process(url)
            queued.remove(url)
        }
        currentFile = nil
        worker = nil
    }

    private var isQuotaExceeded: Bool { quotaExceededDay == Self.utcDay() }

    private func process(_ video: URL) async {
        guard FileManager.default.fileExists(atPath: video.path) else { return }
        let srt = video.deletingPathExtension().appendingPathExtension("srt")
        var failed = false

        if FileManager.default.fileExists(atPath: srt.path) {
            log.notice("Skipping \(video.lastPathComponent, privacy: .public) — subtitle already exists.")
        } else if isQuotaExceeded {
            log.warning("Quota used up, queuing for retry: \(video.lastPathComponent, privacy: .public)")
            failed = true
        } else {
            log.notice("Processing: \(video.lastPathComponent, privacy: .public)")
            failed = await !downloadSubtitle(for: video, to: srt)
        }

        // Retry using the video's location after it was moved into its own folder.
        let finalLocation = organize(video)
        if failed && !retryQueue.contains(finalLocation) {
            retryQueue.append(finalLocation)
        }
    }

    private func downloadSubtitle(for video: URL, to srt: URL) async -> Bool {
        let label = Self.showLabel(video.deletingPathExtension().lastPathComponent)
        let movieHash = MovieHash.compute(video)
        let query = video.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")

        var results: [SubtitleResult] = []
        var matchType = MatchType.name
        var matchedLanguage: String?
        search: for lang in languages {
            for code in [lang] + (Constants.languageAliases[lang] ?? []) {
                (results, matchType) = await client.search(query: query, movieHash: movieHash, language: code)
                if !results.isEmpty {
                    matchedLanguage = code
                    break search
                }
            }
            log.notice("  No \(lang, privacy: .public) subtitles found, trying next language.")
        }

        guard !results.isEmpty else {
            log.warning("No subtitles found for: \(video.lastPathComponent, privacy: .public)")
            Notifier.shared.post("\(label): no subtitles found")
            return false
        }

        let qualified = results.filter { $0.rating >= Constants.minSubtitleRating }
        let best = (qualified.isEmpty ? results : qualified).max { $0.rating < $1.rating }!
        let language = best.attributes.language ?? matchedLanguage ?? "?"
        log.notice("  Language: \(language, privacy: .public) (\(results.count) results), rating \(best.rating), match: \(matchType.rawValue, privacy: .public)")

        guard let fileID = best.attributes.files?.first?.fileID else {
            log.warning("  Best result has no file_id.")
            return false
        }
        log.notice("  Best match: \(best.attributes.release ?? "?", privacy: .public) (file_id=\(fileID))")

        switch await client.downloadLink(fileID: fileID) {
        case .failed:
            return false
        case .quotaExceeded:
            if !isQuotaExceeded {
                quotaExceededDay = Self.utcDay()
                quotaRemaining = 0
                Notifier.shared.post("OpenSubtitles download limit reached, try again tomorrow.")
            }
            return false
        case let .link(link, remaining):
            if let remaining {
                quotaRemaining = remaining
                log.notice("  Downloads remaining today: \(remaining)")
            }
            guard await client.downloadFile(from: link, to: srt) else {
                Notifier.shared.post("\(label): subtitle download failed")
                return false
            }
            log.notice("  Saved: \(srt.lastPathComponent, privacy: .public)")
            Notifier.shared.post("\(label): \(language) subtitle downloaded")
            return true
        }
    }

    /// A video sitting directly in the watch folder gets moved, with its subtitles,
    /// into a subfolder named after it. Returns where the video ended up.
    private func organize(_ video: URL) -> URL {
        guard let folder = watchFolder,
              video.deletingLastPathComponent().resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path
        else { return video }

        let fm = FileManager.default
        let stem = video.deletingPathExtension().lastPathComponent
        let target = folder.appendingPathComponent(stem, isDirectory: true)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for ext in Constants.subtitleExtensions {
                let sub = video.deletingPathExtension().appendingPathExtension(ext)
                if fm.fileExists(atPath: sub.path) {
                    try fm.moveItem(at: sub, to: target.appendingPathComponent(sub.lastPathComponent))
                }
            }
            let moved = target.appendingPathComponent(video.lastPathComponent)
            try fm.moveItem(at: video, to: moved)
            log.notice("Organized: \(video.lastPathComponent, privacy: .public) → \(stem, privacy: .public)/")
            return moved.standardizedFileURL
        } catch {
            log.warning("Could not organize \(video.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return video
        }
    }

    // MARK: Helpers

    nonisolated static func findVideosWithoutSubtitles(in folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var found: [URL] = []
        for case let url as URL in enumerator where Constants.isVideo(url) {
            let srt = url.deletingPathExtension().appendingPathExtension("srt")
            if !FileManager.default.fileExists(atPath: srt.path) {
                found.append(url.standardizedFileURL)
            }
        }
        return found
    }

    nonisolated static func fileSize(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value
    }

    nonisolated static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// OpenSubtitles resets download quotas at midnight UTC.
    nonisolated static func utcDay() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// "Show.Name.S01E02.1080p.WEB" → "Show Name S01E02"
    nonisolated static func showLabel(_ stem: String) -> String {
        let name = stem.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        let ns = name as NSString
        func firstMatch(_ pattern: String) -> NSRange? {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            return regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length))?.range
        }
        if let r = firstMatch(#"s\d{1,2}e\d{1,2}"#) {
            return ns.substring(to: NSMaxRange(r)).trimmingCharacters(in: .whitespaces)
        }
        if let r = firstMatch(#"\b(19|20)\d{2}\b"#) {
            return ns.substring(to: NSMaxRange(r)).trimmingCharacters(in: .whitespaces)
        }
        if let r = firstMatch(#"\b(\d{3,4}p|4k|2160p)\b"#) {
            return ns.substring(to: r.location).trimmingCharacters(in: .whitespaces)
        }
        return name.trimmingCharacters(in: .whitespaces)
    }
}
