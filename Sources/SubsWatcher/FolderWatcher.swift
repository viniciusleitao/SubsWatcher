import CoreServices
import Foundation

/// Watches one or more folder trees with FSEvents and reports files that were created or
/// renamed/moved into it. Callbacks arrive on the main queue.
@MainActor
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let paths: [String]
    private let onFiles: @MainActor ([URL]) -> Void

    init(paths: [String], onFiles: @escaping @MainActor ([URL]) -> Void) {
        self.paths = paths
        self.onFiles = onFiles
    }

    func start() {
        guard stream == nil, !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let names = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let interesting = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed)
            let isFile = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            var urls: [URL] = []
            for i in 0..<min(count, names.count) where flags[i] & isFile != 0 && flags[i] & interesting != 0 {
                urls.append(URL(fileURLWithPath: names[i]))
            }
            guard !urls.isEmpty else { return }
            MainActor.assumeIsolated {
                let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
                watcher.onFiles(urls)
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags
        ) else {
            log.error("Could not create FSEvents stream for \(self.paths.joined(separator: ", "), privacy: .public)")
            return
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
