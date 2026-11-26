import Foundation
import os

enum Constants {
    static let bundleID = "com.viniciusleitao.subswatcher"
    static let baseURL = URL(string: "https://api.opensubtitles.com/api/v1")!
    static let userAgent = "SubsWatcher v1.0"

    static let minSubtitleRating = 6.0
    static let quotaWarnThreshold = 5

    /// How often to poll a new file's size while it is still being written.
    static let settleInterval: Duration = .seconds(2)
    /// Give up waiting for a file to finish copying/downloading after this many polls (~30 min).
    static let settleMaxPolls = 900

    static let videoExtensions: Set<String> = ["mp4", "mkv", "avi", "mov", "wmv", "flv", "m4v", "ts", "webm"]
    static let subtitleExtensions = ["srt", "vtt", "ass", "ssa"]
    static let availableLanguages = ["pt-BR", "en", "es", "fr", "de", "it", "ja", "zh", "ko", "ru"]
    static let languageAliases: [String: [String]] = ["pt-BR": ["pb"]]

    /// Where the old Python version kept its files (used once to migrate preferences).
    static let legacyDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SubsWatcher", isDirectory: true)

    static func isVideo(_ url: URL) -> Bool {
        !url.lastPathComponent.hasPrefix(".") && videoExtensions.contains(url.pathExtension.lowercased())
    }
}

let log = Logger(subsystem: Constants.bundleID, category: "main")
