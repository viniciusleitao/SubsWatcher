import AppKit
import Observation
import ServiceManagement
import SwiftUI  // Array.move(fromOffsets:toOffset:)

/// Why a video ended up without a subtitle. Decides when it's tried again on its own.
enum FailureReason: Sendable {
    /// OpenSubtitles has nothing yet. Subtitles often get uploaded days after a release.
    case notFound
    /// The daily download limit ran out. It resets at midnight UTC.
    case quotaExceeded
    /// A network or server problem, usually short-lived.
    case error

    var label: String {
        switch self {
        case .notFound: "No subtitles yet"
        case .quotaExceeded: "Daily limit reached"
        case .error: "Couldn't download"
        }
    }
}

struct FailedVideo: Identifiable, Sendable {
    let url: URL
    let reason: FailureReason
    let failedAt: Date
    var id: URL { url }
    var name: String { AppModel.showLabel(AppModel.searchName(url)) }
}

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
    /// Videos that didn't get a subtitle. Retried automatically (see `isDue`) or from the menu.
    private(set) var failures: [FailedVideo] = []
    private(set) var currentFile: String?
    /// Videos waiting behind the current one.
    private(set) var pendingCount = 0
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
    @ObservationIgnored private var autoRetry: Task<Void, Never>?
    /// Videos queued by a retry, so "no subtitles found" isn't announced again.
    @ObservationIgnored private var retrying: Set<URL> = []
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
        startAutoRetry()
        if watchFolders.isEmpty {
            addFolders()
        } else {
            updateWatching()
        }
    }

    // MARK: Derived UI state

    var isProcessing: Bool { currentFile != nil }

    var quotaWarning: String? {
        guard let remaining = quotaRemaining, remaining < Constants.quotaWarnThreshold else { return nil }
        return "⚠ \(remaining) downloads left today"
    }

    var statusTitle: String {
        guard isConfigured else { return "Add your OpenSubtitles key to start" }
        let available = watchFolders.filter { !unavailableFolders.contains($0) }
        let missing = watchFolders.count - available.count
        let suffix = missing > 0 ? " (\(missing) missing)" : ""
        switch available.count {
        case 0:
            return watchFolders.isEmpty ? "No folders yet. Add one in Settings." : "Can't find your folders"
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
        panel.prompt = "Add"
        panel.message = "Pick the folders where your videos go"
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
                ? "You're already watching \(name(url))."
                : "\(name(url)) is part of \(name(clash)), which you're already watching."
        }.joined(separator: "\n") + "\n\nYou can't watch a folder and a folder inside it."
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

    /// Retries every failed video now, whatever the reason.
    func retryAll() {
        quotaExceededDay = nil  // Let the server say whether the limit is still reached.
        retry(failures)
    }

    func retry(_ video: FailedVideo) {
        if video.reason == .quotaExceeded { quotaExceededDay = nil }
        retry([video])
    }

    /// Drops a video from the failed list. It comes back if a later scan still finds it without subtitles.
    func dismiss(_ video: FailedVideo) {
        failures.removeAll { $0.url == video.url }
    }

    /// Clears the failed list. Videos still without subtitles come back on a later scan.
    func dismissAll() {
        failures.removeAll()
    }

    private func retry(_ videos: [FailedVideo]) {
        let urls = Set(videos.map(\.url))
        failures.removeAll { urls.contains($0.url) }
        for url in videos.map(\.url) where FileManager.default.fileExists(atPath: url.path) {
            retrying.insert(url)
            enqueue(url)
        }
    }

    /// Checks the failed list every few minutes and retries what's due.
    private func startAutoRetry() {
        autoRetry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Constants.autoRetryCheckInterval)
                guard let self else { return }
                let due = self.failures.filter { self.isDue($0) }
                if !due.isEmpty {
                    log.notice("Auto-retrying \(due.count) video(s).")
                    self.retry(due)
                }
            }
        }
    }

    private func isDue(_ video: FailedVideo) -> Bool {
        if video.reason == .quotaExceeded && isQuotaExceeded { return false }
        return nextRetry(for: video) <= .now
    }

    /// When a failed video is tried again on its own. It may run up to a check interval later.
    func nextRetry(for video: FailedVideo) -> Date {
        switch video.reason {
        case .quotaExceeded: Self.nextUTCMidnight(after: video.failedAt)  // The limit resets then.
        case .notFound: video.failedAt.addingTimeInterval(Constants.notFoundRetryInterval)
        case .error: video.failedAt.addingTimeInterval(Constants.errorRetryInterval)
        }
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
        // A video that just failed was moved into its own folder, which looks like a new file.
        // It's retried on the failed list's schedule instead of being searched again right away.
        guard Constants.isVideo(url), !queued.contains(url), !failures.contains(where: { $0.url == url }),
              settling.insert(url).inserted
        else { return }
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
        pendingCount = queue.count
        if worker == nil {
            worker = Task { await drainQueue() }
        }
    }

    private func drainQueue() async {
        while !queue.isEmpty {
            let url = queue.removeFirst()
            pendingCount = queue.count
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
        let isRetry = retrying.remove(video) != nil
        var failure: FailureReason?

        if FileManager.default.fileExists(atPath: srt.path) {
            log.notice("Skipping \(video.lastPathComponent, privacy: .public) — subtitle already exists.")
        } else if isQuotaExceeded {
            log.warning("Quota used up, queuing for retry: \(video.lastPathComponent, privacy: .public)")
            failure = .quotaExceeded
        } else {
            log.notice("Processing: \(video.lastPathComponent, privacy: .public)")
            failure = await downloadSubtitle(for: video, to: srt)
        }

        // Retry using the video's location after it was moved into its own folder.
        let finalLocation = organize(video)
        if failure == .notFound && !isRetry {
            Notifier.shared.post("No subtitles for \(Self.showLabel(Self.searchName(video))) yet. Will try again later.")
        }
        if let failure {
            failures.removeAll { $0.url == finalLocation }
            failures.append(FailedVideo(url: finalLocation, reason: failure, failedAt: .now))
        }
    }

    /// Returns nil on success, or why it failed.
    private func downloadSubtitle(for video: URL, to srt: URL) async -> FailureReason? {
        let stem = Self.searchName(video)
        let label = Self.showLabel(stem)
        let movieHash = MovieHash.compute(video)
        let query = stem
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")

        var results: [SubtitleResult] = []
        var matchType = MatchType.name
        var matchedLanguage: String?
        var searchFailed = false
        search: for lang in languages {
            for code in [lang] + (Constants.languageAliases[lang] ?? []) {
                guard let found = await client.search(query: query, movieHash: movieHash, language: code) else {
                    searchFailed = true
                    continue
                }
                (results, matchType) = found
                if !results.isEmpty {
                    matchedLanguage = code
                    break search
                }
            }
            log.notice("  No \(lang, privacy: .public) subtitles found, trying next language.")
        }

        guard !results.isEmpty else {
            if searchFailed {
                log.warning("Search failed for: \(video.lastPathComponent, privacy: .public)")
                return .error
            }
            log.warning("No subtitles found for: \(video.lastPathComponent, privacy: .public)")
            return .notFound
        }

        let qualified = results.filter { $0.rating >= Constants.minSubtitleRating }
        let best = (qualified.isEmpty ? results : qualified).max { $0.rating < $1.rating }!
        let language = best.attributes.language ?? matchedLanguage ?? "?"
        log.notice("  Language: \(language, privacy: .public) (\(results.count) results), rating \(best.rating), match: \(matchType.rawValue, privacy: .public)")

        guard let fileID = best.attributes.files?.first?.fileID else {
            log.warning("  Best result has no file_id.")
            return .error
        }
        log.notice("  Best match: \(best.attributes.release ?? "?", privacy: .public) (file_id=\(fileID))")

        switch await client.downloadLink(fileID: fileID) {
        case .failed:
            return .error
        case .quotaExceeded:
            if !isQuotaExceeded {
                quotaExceededDay = Self.utcDay()
                quotaRemaining = 0
                Notifier.shared.post("OpenSubtitles daily limit reached. Will finish the rest tomorrow.")
            }
            return .quotaExceeded
        case let .link(link, remaining):
            if let remaining {
                quotaRemaining = remaining
                log.notice("  Downloads remaining today: \(remaining)")
            }
            guard await client.downloadFile(from: link, to: srt) else {
                Notifier.shared.post("Couldn't download subtitles for \(label). Will try again soon.")
                return .error
            }
            log.notice("  Saved: \(srt.lastPathComponent, privacy: .public)")
            Notifier.shared.post("\(language) subtitles ready for \(label)")
            return nil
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

    /// The file name without its video extensions: "Show.S01E01.mkv.mp4" → "Show.S01E01".
    /// A leftover "mkv" in the search query keeps OpenSubtitles from matching anything.
    nonisolated static func searchName(_ video: URL) -> String {
        var url = video.deletingPathExtension()
        while Constants.videoExtensions.contains(url.pathExtension.lowercased()) {
            url = url.deletingPathExtension()
        }
        return url.lastPathComponent
    }

    nonisolated static func nextUTCMidnight(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.nextDate(after: date, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime)!
    }

    /// OpenSubtitles resets download quotas at midnight UTC.
    nonisolated static func utcDay(_ date: Date = .now) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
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
