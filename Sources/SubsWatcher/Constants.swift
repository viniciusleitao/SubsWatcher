import Foundation
import os

enum Constants {
    static let bundleID = "com.viniciusleitao.subswatcher"
    static let baseURL = URL(string: "https://api.opensubtitles.com/api/v1")!
    /// OpenSubtitles asks every app to send its real name and version.
    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    static let userAgent = "SubsWatcher v\(appVersion)"

    static let minSubtitleRating = 6.0
    static let quotaWarnThreshold = 5

    /// How often to poll a new file's size while it is still being written.
    static let settleInterval: Duration = .seconds(2)
    /// Give up waiting for a file to finish copying/downloading after this many polls (~30 min).
    static let settleMaxPolls = 900

    /// How often the failed list is checked for videos due another try.
    static let autoRetryCheckInterval: Duration = .seconds(5 * 60)
    /// Subtitles for new releases often show up a day or two later, so keep looking.
    static let notFoundRetryInterval: TimeInterval = 6 * 60 * 60
    static let errorRetryInterval: TimeInterval = 15 * 60

    static let videoExtensions: Set<String> = ["mp4", "mkv", "avi", "mov", "wmv", "flv", "m4v", "ts", "webm"]
    static let subtitleExtensions = ["srt", "vtt", "ass", "ssa"]
    /// OpenSubtitles language codes offered in the menu. The three preferred languages come
    /// first; the rest are sorted by English name.
    static let availableLanguages = [
        "pt-BR", "en", "es",
        "ar", "zh-CN", "zh-TW", "cs", "da", "nl", "fi", "fr", "de", "el", "he", "hi", "hu",
        "id", "it", "ja", "ko", "no", "pl", "pt-PT", "ro", "ru", "sv", "th", "tr", "uk", "vi",
    ]
    /// Extra codes searched when the main code finds nothing (OpenSubtitles tags some
    /// subtitles with regional or legacy codes).
    static let languageAliases: [String: [String]] = [
        "pt-BR": ["pb"],
        "es": ["ea", "sp"],  // Spanish (Latin America), Spanish (Europe)
    ]
    /// Codes saved by older versions that are no longer valid OpenSubtitles codes.
    static let legacyLanguageCodes: [String: String] = ["zh": "zh-CN"]

    /// Where the old Python version kept its files (used once to migrate preferences).
    static let legacyDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SubsWatcher", isDirectory: true)

    static func isVideo(_ url: URL) -> Bool {
        !url.lastPathComponent.hasPrefix(".") && videoExtensions.contains(url.pathExtension.lowercased())
    }
}

let log = Logger(subsystem: Constants.bundleID, category: "main")
