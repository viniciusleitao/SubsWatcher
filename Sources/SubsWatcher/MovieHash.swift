import Foundation

/// OpenSubtitles hash: file size plus the first and last 64 KB read as little-endian
/// 64-bit integers, summed with wrap-around.
enum MovieHash {
    private static let chunkSize = 65536

    static func compute(_ url: URL) -> String? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size >= UInt64(chunkSize) else { return nil }

            var hash = size
            func add(_ data: Data) {
                data.withUnsafeBytes { raw in
                    for offset in stride(from: 0, to: data.count - data.count % 8, by: 8) {
                        hash &+= UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    }
                }
            }
            try handle.seek(toOffset: 0)
            add(try handle.read(upToCount: chunkSize) ?? Data())
            try handle.seek(toOffset: size - UInt64(chunkSize))
            add(try handle.read(upToCount: chunkSize) ?? Data())
            return String(format: "%016llx", hash)
        } catch {
            log.error("Cannot hash \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
