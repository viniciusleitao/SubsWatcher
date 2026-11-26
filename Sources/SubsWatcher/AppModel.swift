import AppKit
import Observation
import ServiceManagement
import SwiftUI  // Array.move(fromOffsets:toOffset:)

/// App state and the subtitle pipeline. Everything here runs on the main actor;
/// network calls suspend on the client actor, so the UI never blocks and no locks are needed.
@MainActor
@Observable
final class AppModel {
    private(set) var watchFolders: [URL]
    /// Watched folders that don't exist right now, such as one on a drive that isn't plugged in.
    private(set) var unavailableFolders: Set<URL> = []
    private(set) var languages: [String]
    private(set) var quotaRemaining: Int?
    private(set) var retryQueue: [URL] = []
    private(set) var currentFile: String?
    private(set) var isConfigured: Bool
    private(set) var launchAtLogin: Bool
    private(set) var notificationPermission: Notifier.Permission = .allowed

    @ObservationIgnored private var credentials: Credentials
    @ObservationIgnored private let client: OpenSubtitlesClient
    @ObservationIgnored private var watcher: FolderWatcher?
    /// The folders the current watcher covers, to tell which ones just became available.
    @ObservationIgnored private var watchedFolders: [URL] = []
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var queued: Set<URL> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var settling: Set<URL> = []
    /// UTC day (yyyy-MM-dd) on which OpenSubtitles said the daily quota was used up.
    @ObservationIgnored private var quotaExceededDay: String?

    init() {
        Preferences.migrateIfNeeded()
        watchFolders = Preferences.watchFolders
        languages = Preferences.languages
        credentials = Credentials.load()
        isConfigured = !credentials.apiKey.isEmpty
        launchAtLogin = SMAppService.mainApp.status == .enabled
        client = OpenSubtitlesClient(credentials: credentials)
    }

    func start() async {
        Notifier.shared.setUp()
        observeActivation()
        refreshNotificationPermission()
        if !isConfigured || credentials.needsPassword {
            log.notice("OpenSubtitles account incomplete — asking for it.")
            SettingsWindow.shared.show(model: self, tab: .account)
        }
        await client.login()
        observeVolumes()
        if watchFolders.isEmpty {
            addFolders()
        } else {
            updateWatching()
        }
    }

    // MARK: Derived UI state

    var quotaWarning: String? {
        guard let remaining = quotaRemaining, remaining < Constants.quotaWarnThreshold else { return nil }
        return "⚠ \(remaining) downloads left today"
    }

    var statusTitle: String {
        guard isConfigured else { return "Not set up — add your OpenSubtitles API key" }
        let available = watchFolders.filter { !unavailableFolders.contains($0) }
        let missing = watchFolders.count - available.count
        let suffix = missing > 0 ? " (\(missing) unavailable)" : ""
        switch available.count {
        case 0:
            return watchFolders.isEmpty ? "Not watching any folder" : "No watched folder available" + suffix
        case 1:
            let path = (available[0].path as NSString).abbreviatingWithTildeInPath
            let label = path.count <= 45 ? path : "…" + path.suffix(42)
            return "Watching: \(label)" + suffix
        default:
            return "Watching \(available.count) folders" + suffix
        }
    }

    // MARK: Actions

    /// Asks for folders to add. Folders inside, or containing, one already watched are refused,
    /// since a video would then belong to two folders.
    func addFolders() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        panel.message = "Select folders to watch for new videos:"
        panel.directoryURL = watchFolders.last
        guard panel.runModal() == .OK else {
            log.notice("Folder picker cancelled.")
            return
        }

        var updated = watchFolders
        var refused: [(URL, URL)] = []
        for url in panel.urls.map(\.standardizedFileURL) {
            if let clash = updated.first(where: { Self.overlaps(url, $0) }) {
                refused.append((url, clash))
            } else {
                updated.append(url)
            }
        }
        if updated != watchFolders { saveFolders(updated) }
        if !refused.isEmpty { Self.explainRefused(refused) }
    }

    func removeFolder(_ folder: URL) {
        saveFolders(watchFolders.filter { $0 != folder })
    }

    private func saveFolders(_ updated: [URL]) {
        watchFolders = updated
        Preferences.watchFolders = updated
        log.notice("Watched folders: \(updated.map(\.path).joined(separator: ", "), privacy: .public)")
        updateWatching()
    }

    /// True when the folders are the same or one is inside the other.
    nonisolated static func overlaps(_ a: URL, _ b: URL) -> Bool {
        let a = a.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let b = b.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return a.starts(with: b) || b.starts(with: a)
    }

    private static func explainRefused(_ refused: [(URL, URL)]) {
        func name(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }
        let alert = NSAlert()
        alert.messageText = refused.count == 1 ? "This folder can't be added" : "These folders can't be added"
        alert.informativeText = refused.map { url, clash in
            url.resolvingSymlinksInPath().path == clash.resolvingSymlinksInPath().path
                ? "\(name(url)) is already watched."
                : "\(name(url)) overlaps \(name(clash)), which is already watched."
        }.joined(separator: "\n") + "\n\nFolders inside each other can't both be watched."
        alert.runModal()
    }

    /// Supported languages not yet in the list, for the Settings "+" menu.
    var missingLanguages: [String] { Constants.availableLanguages.filter { !languages.contains($0) } }

    /// Languages are searched in list order, so a new one goes last.
    func addLanguage(_ lang: String) {
        guard !languages.contains(lang) else { return }
        saveLanguages(languages + [lang])
    }

    func removeLanguage(_ lang: String) {
        guard languages.count > 1 else { return }  // At least one has to stay.
        saveLanguages(languages.filter { $0 != lang })
    }

    func moveLanguages(from source: IndexSet, to destination: Int) {
        var reordered = languages
        reordered.move(fromOffsets: source, toOffset: destination)
        saveLanguages(reordered)
    }

    private func saveLanguages(_ updated: [String]) {
        languages = updated
        Preferences.languages = updated
        log.notice("Languages updated: \(self.languages.joined(separator: ", "), privacy: .public)")
    }

    func scan() {
        watchFolders.filter(Self.isDirectory).forEach(scan)
    }

    private func scan(_ folder: URL) {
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

    /// Asks for notification permission, or, if macOS won't ask again because notifications
    /// were turned off, opens System Settings so the user can turn them on.
    func enableNotifications() {
        Task {
            if await Notifier.shared.permission() == .notAsked {
                notificationPermission = await Notifier.shared.requestPermission()
            } else {
                Notifier.shared.openSystemSettings()
            }
        }
    }

    func refreshNotificationPermission() {
        Task { notificationPermission = await Notifier.shared.permission() }
    }

    /// Notifications may have been switched on or off in System Settings while we were away.
    private func observeActivation() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshNotificationPermission() }
        }
    }

    /// The saved OpenSubtitles account, for the Settings window to edit.
    var account: Credentials { credentials }

    func saveAccount(_ account: Credentials) {
        let updated = Credentials(
            apiKey: account.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            username: account.username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: account.password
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

    /// Watches every folder that exists right now, and scans the ones that weren't watched yet.
    /// Runs again when the list changes or a drive is mounted or ejected.
    private func updateWatching() {
        let available = watchFolders.filter(Self.isDirectory)
        unavailableFolders = Set(watchFolders.filter { !available.contains($0) })
        guard available != watchedFolders else { return }

        let added = available.filter { !watchedFolders.contains($0) }
        watcher?.stop()
        watcher = nil
        watchedFolders = available
        if !available.isEmpty {
            let watcher = FolderWatcher(paths: available.map(\.path)) { [weak self] urls in
                urls.forEach { self?.fileAppeared($0) }
            }
            watcher.start()
            self.watcher = watcher
        }
        for folder in unavailableFolders {
            log.notice("Unavailable: \(folder.path, privacy: .public)")
        }
        for folder in added {
            log.notice("Watching \(folder.path, privacy: .public)")
            scan(folder)
        }
    }

    /// A watched folder on an external drive comes and goes with the drive.
    private func observeVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWatching() }
            }
        }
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

    /// A video sitting directly in a watched folder gets moved, with its subtitles,
    /// into a subfolder named after it. Returns where the video ended up.
    private func organize(_ video: URL) -> URL {
        let parent = video.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard let folder = watchFolders.first(where: { $0.resolvingSymlinksInPath().path == parent })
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
