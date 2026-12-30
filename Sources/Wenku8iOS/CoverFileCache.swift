import Foundation
import UIKit

/// Cover images, kept on disk so a book's cover is downloaded once and then shown from the
/// device forever.
///
/// `AsyncImage` was enough to display them but not to keep them: it leans on the shared
/// `URLCache`, which the system is free to purge and which a fresh install starts empty. The
/// result was a handful of covers spinning again after every update, for images that had
/// already been downloaded many times.
///
/// Files live under Application Support rather than Caches for the same reason: Caches is
/// exactly what the system empties when space is short.
final class CoverFileCache: @unchecked Sendable {
    static let shared = CoverFileCache()

    private let directory: URL
    private let memory = NSCache<NSString, UIImage>()
    private let session: URLSession
    /// URLs that failed recently, keyed by URL string → failure timestamp, so a transient
    /// outage does not break a cover forever while still avoiding tight retry loops.
    private var failed: [String: Date] = [:]
    private let failedTTL: TimeInterval = 60
    private let maxDiskBytes: Int64 = 150 * 1024 * 1024
    private var writesSinceTrim = 0
    private let lock = NSLock()

    private init() {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        var dir = base.appendingPathComponent("Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        directory = dir

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: configuration)

        memory.countLimit = 240
    }

    /// The image for a cover URL, from memory, from disk, or from the network in that order.
    ///
    /// A `file:` URL is a cover the app already downloaded for offline reading; it is read in
    /// place rather than fetched, since `URLSession` cannot load it.
    func image(for url: URL) async -> UIImage? {
        let key = url.absoluteString as NSString
        if let cached = memory.object(forKey: key) { return cached }

        if url.isFileURL {
            guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                return nil
            }
            memory.setObject(image, forKey: key)
            return image
        }

        if isRecentlyFailed(url.absoluteString) { return nil }

        let file = directory.appendingPathComponent(Self.fileName(for: url))
        if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            memory.setObject(image, forKey: key)
            return image
        }

        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let image = UIImage(data: data) else {
            lock.lock()
            failed[url.absoluteString] = Date()
            lock.unlock()
            return nil
        }

        try? data.write(to: file, options: .atomic)
        memory.setObject(image, forKey: key)
        scheduleTrimIfNeeded()
        return image
    }

    private func scheduleTrimIfNeeded() {
        lock.lock()
        writesSinceTrim += 1
        let shouldTrim = writesSinceTrim >= 25
        if shouldTrim { writesSinceTrim = 0 }
        lock.unlock()
        guard shouldTrim else { return }

        let dir = directory
        let limit = maxDiskBytes
        Task.detached(priority: .utility) {
            Self.trimDiskCache(in: dir, maxBytes: limit)
        }
    }

    /// Evicts the least-recently-used cover files once the cache exceeds `maxBytes`.
    private static func trimDiskCache(in directory: URL, maxBytes: Int64) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var entries: [Entry] = []
        var total: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            let modified = vals.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, size: size, modified: modified))
            total += size
        }

        guard total > maxBytes else { return }
        let target = Int64(Double(maxBytes) * 0.8)
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    private func isRecentlyFailed(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let when = failed[key] else { return false }
        if Date().timeIntervalSince(when) > failedTTL {
            failed.removeValue(forKey: key)
            return false
        }
        return true
    }

    /// Keeps the file name stable per URL and safe for the file system.
    private static func fileName(for url: URL) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
        return String(hash, radix: 16) + "." + ext
    }
}
