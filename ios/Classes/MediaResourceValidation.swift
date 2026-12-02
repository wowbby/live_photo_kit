import Foundation

struct MediaResourceEvidence {
    let type: Int
    let bytes: Int64
}

struct MediaResourceAssessment {
    let status: String
    let canPreview: Bool
    let exportReady: Bool
}

enum MediaResourceValidation {
    static func assess(isLive: Bool, resources: [MediaResourceEvidence], expectedCount: Int,
                       readableImage: Bool, playableVideo: Bool, pairingMatches: Bool?) -> MediaResourceAssessment {
        // PHAssetResourceType.photo == 1 and .pairedVideo == 9 describe the
        // unmodified originals. Edited fullSize resources must not replace them.
        let hasPhoto = resources.contains { $0.type == 1 && $0.bytes > 0 }
        let hasVideo = resources.contains { $0.type == 9 && $0.bytes > 0 }
        let allWritten = expectedCount > 0 && resources.count == expectedCount
            && resources.allSatisfy { $0.bytes > 0 }
        let originalImageReady = hasPhoto && readableImage
        let pairReady = originalImageReady && hasVideo && playableVideo && pairingMatches != false
        let complete = allWritten && (isLive ? pairReady : originalImageReady)
        return MediaResourceAssessment(
            status: complete ? (isLive ? "verified" : "still") : "incomplete",
            canPreview: isLive && pairReady,
            exportReady: complete
        )
    }
}

/// Accessed on the adapter's serial worker queue only.
final class MediaInspectionGate {
    private var active: [String: UUID] = [:]
    func begin(_ id: String) -> UUID {
        let token = UUID()
        active[id] = token
        return token
    }
    func isCurrent(_ id: String, token: UUID) -> Bool { active[id] == token }
    @discardableResult func finish(_ id: String, token: UUID) -> Bool {
        guard isCurrent(id, token: token) else { return false }
        active.removeValue(forKey: id)
        return true
    }
}

/// Cache access and snapshot creation run on the adapter's serial worker queue.
/// A forced read never returns old bytes just because Photos' date is unchanged.
enum MediaResourceCache {
    static func canReuse(_ value: [String: Any], cachedDate: Date?, assetDate: Date?, refresh: Bool) -> Bool {
        !refresh && value["exportReady"] as? Bool == true && cachedDate != nil && cachedDate == assetDate
            && filesMatch(value["resources"] as? [[String: Any]] ?? [])
    }

    static func filesMatch(_ resources: [[String: Any]]) -> Bool {
        !resources.isEmpty && resources.allSatisfy {
            guard let path = $0["path"] as? String, let bytes = $0["bytes"] as? Int64, bytes > 0 else { return false }
            return fileSize(URL(fileURLWithPath: path)) == bytes
        }
    }

    static func fileSize(_ file: URL) -> Int64 {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return 0 }
        return Int64(size)
    }
}

/// Owns stable original bytes until the preview and any outstanding Photos
/// request release them. Refresh may unlink the source cache in the meantime.
final class MediaPreviewSnapshot {
    let resourceURLs: [URL]
    private let directory: URL

    init(value: [String: Any], stillPath: String, videoPath: String,
         root: URL = FileManager.default.temporaryDirectory) throws {
        let portable = value["format"] as? String == "portableMotion"
        guard (portable || value["format"] as? String == "livePhoto"), value["canPreview"] as? Bool == true,
              value["stillPath"] as? String == stillPath, value["videoPath"] as? String == videoPath,
              stillPath != videoPath,
              let resources = value["resources"] as? [[String: Any]],
              let photo = resources.first(where: { $0["path"] as? String == stillPath && $0["role"] as? String == (portable ? "image" : "originalPhoto") }),
              let video = resources.first(where: { $0["path"] as? String == videoPath && $0["role"] as? String == (portable ? "video" : "pairedVideo") }),
              (portable || (photo["isOriginal"] as? Bool == true && video["isOriginal"] as? Bool == true)),
              MediaResourceCache.filesMatch([photo, video]) else {
            throw SnapshotError.invalidResources
        }
        let directory = root.appendingPathComponent("LivePhotoPreview-" + UUID().uuidString, isDirectory: true)
        let manager = FileManager.default
        var urls: [URL] = []
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            for (index, path) in [stillPath, videoPath].enumerated() {
                let source = URL(fileURLWithPath: path)
                let destination = directory.appendingPathComponent("\(index)-" + source.lastPathComponent)
                do { try manager.linkItem(at: source, to: destination) }
                catch { try manager.copyItem(at: source, to: destination) }
                urls.append(destination)
            }
            // Also validate the actual snapshot; do not present partial copies.
            guard zip(urls, [photo, video]).allSatisfy({ url, resource in
                MediaResourceCache.fileSize(url) == resource["bytes"] as? Int64
            }) else { throw SnapshotError.invalidResources }
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        self.directory = directory
        resourceURLs = urls
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private enum SnapshotError: LocalizedError {
        case invalidResources
        var errorDescription: String? { "原始实况缓存未通过校验或已失效，请重新读取照片后预览。" }
    }
}

/// Accessed only on the adapter's serial worker queue. Export consumes the
/// original cache URLs, so those directories must remain until all leases end.
final class MediaResourceLeases {
    private var tokens: [String: URL] = [:]
    private var retired: Set<URL> = []

    func retain(value: [String: Any], directory: URL, stillPath: String, videoPath: String?) throws -> String {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard value["exportReady"] as? Bool == true,
              value["stillPath"] as? String == stillPath,
              value["videoPath"] as? String == videoPath,
              let resources = value["resources"] as? [[String: Any]],
              MediaResourceCache.filesMatch(resources),
              resources.allSatisfy({ resource in
                  guard let path = resource["path"] as? String else { return false }
                  return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.path + "/")
              }), (!retired.contains(root) || tokens.values.contains(root)) else { throw LeaseError.invalidResources }
        let token = UUID().uuidString
        tokens[token] = root
        return token
    }

    func matchesRetained(directory: URL) -> Bool {
        tokens.values.contains(directory.standardizedFileURL.resolvingSymlinksInPath())
    }

    func retire(_ directory: URL) {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        retired.insert(root)
        cleanIfUnleased(root)
    }

    func release(_ token: String) {
        guard let directory = tokens.removeValue(forKey: token) else { return }
        cleanIfUnleased(directory)
    }

    /// No Dart consumer survives its engine. Release all retired directories
    /// once the adapter has cancelled inspections and invalidated its cache.
    func releaseAll() {
        tokens.removeAll()
        for directory in Array(retired) { cleanIfUnleased(directory) }
    }

    private func cleanIfUnleased(_ directory: URL) {
        guard retired.contains(directory), !tokens.values.contains(directory) else { return }
        try? FileManager.default.removeItem(at: directory)
        retired.remove(directory)
    }

    private enum LeaseError: LocalizedError {
        case invalidResources
        var errorDescription: String? { "原始导出资源已失效或不完整，请重新读取后导出。" }
    }
}

/// Worker-queue owned. Retired versions count against the same quota until the
/// last result or preview releases them.
final class AlbumCacheBudget {
    private let maxBytes: Int64
    private let maxEntries: Int
    private var sizes: [URL: Int64] = [:]
    private var oldestFirst: [URL] = []
    private var writing = Set<URL>()

    init(maxBytes: Int64 = 2 * 1024 * 1024 * 1024, maxEntries: Int = 64) {
        self.maxBytes = maxBytes
        self.maxEntries = maxEntries
    }

    func victims(adding bytes: Int64, newEntry: Bool = true, pinned: (URL) -> Bool) -> [URL]? {
        guard bytes >= 0, bytes <= maxBytes else { return nil }
        let entries = sizes.count + (newEntry ? 1 : 0)
        var used = sizes.values.reduce(Int64(0), +)
        var victims: [URL] = []
        for directory in oldestFirst {
            if used <= maxBytes - bytes && entries - victims.count <= maxEntries { break }
            if writing.contains(directory) || pinned(directory) { continue }
            used -= sizes[directory] ?? 0
            victims.append(directory)
        }
        return used <= maxBytes - bytes && entries - victims.count <= maxEntries ? victims : nil
    }

    // Reserve each chunk before disk I/O. Partial versions cannot be evicted while their Photos requests are running.
    func reserve(_ directory: URL, additionalBytes: Int64, pinned: (URL) -> Bool) -> [URL]? {
        guard let result = victims(adding: additionalBytes, newEntry: sizes[directory] == nil, pinned: pinned) else { return nil }
        writing.insert(directory)
        sizes[directory, default: 0] += additionalBytes
        return result
    }

    func insert(_ directory: URL, bytes: Int64) {
        writing.remove(directory)
        sizes[directory] = bytes
        touch(directory)
    }
    func touch(_ directory: URL) {
        guard sizes[directory] != nil else { return }
        oldestFirst.removeAll { $0 == directory }
        oldestFirst.append(directory)
    }
    func remove(_ directory: URL) {
        writing.remove(directory)
        sizes.removeValue(forKey: directory)
        oldestFirst.removeAll { $0 == directory }
    }
}

/// An exclusive lock protects each engine's UUID directory across processes.
/// Crashed engines leave an unlocked marker for the next startup to reclaim.
final class AlbumCacheSession {
    let directory: URL
    private let lock: Int32

    init(root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Serialize creation and sweep: another engine may be opening its lock.
        let guardFD = open(root.appendingPathComponent(".sessions.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard guardFD >= 0 else { throw POSIXError(.EACCES) }
        defer { close(guardFD) }
        guard flock(guardFD, LOCK_EX) == 0 else { throw POSIXError(.EBUSY) }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        for path in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
            guard let info = try? path.resourceValues(forKeys: keys), info.isDirectory == true,
                  info.isSymbolicLink != true else { continue }
            let name = path.lastPathComponent
            if name.hasPrefix("session-"), UUID(uuidString: String(name.dropFirst(8))) != nil {
                let fd = open(path.appendingPathComponent(".owner").path, O_RDWR | O_NOFOLLOW)
                if fd >= 0 {
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 { try? fm.removeItem(at: path) }
                    close(fd)
                }
            } else if UUID(uuidString: name) != nil,
                      let date = info.contentModificationDate, date.timeIntervalSinceNow < -7 * 86400,
                      fm.fileExists(atPath: path.appendingPathComponent("originals").path) {
                // Pre-session releases put original copies directly in UUID folders.
                try? fm.removeItem(at: path)
            }
        }
        directory = root.appendingPathComponent("session-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let fd = open(directory.appendingPathComponent(".owner").path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            try? fm.removeItem(at: directory)
            throw POSIXError(.EBUSY)
        }
        lock = fd
    }

    deinit { close(lock) }
}
