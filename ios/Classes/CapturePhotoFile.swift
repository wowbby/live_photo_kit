import Foundation
import Darwin

/// An exclusive file in an existing app-owned draft directory. Open directory
/// descriptors prevent a later symlink swap from redirecting writes or cleanup.
/// All operations and destruction are owned by the capture worker queue.
final class CapturePhotoFile {
    let path: String
    private let parent: Int32
    private var descriptor: Int32
    private let name: String
    private let device: dev_t
    private let inode: ino_t

    init(path: String, isMovie: Bool = false, appRoot: URL = URL(fileURLWithPath: NSHomeDirectory())) throws {
        let root = appRoot.standardizedFileURL
        let canonicalRoot = root.resolvingSymlinksInPath()
        guard path.hasPrefix("/"), !path.contains("\0"),
              URL(fileURLWithPath: path).standardizedFileURL.path == path else {
            throw Self.failure("拍摄目标必须是规范的应用私有绝对路径。")
        }
        let prefix: String
        if path.hasPrefix(root.path + "/") { prefix = root.path + "/" }
        else if path.hasPrefix(canonicalRoot.path + "/") { prefix = canonicalRoot.path + "/" }
        else { throw Self.failure("拍摄目标必须位于应用私有草稿目录。") }
        let parts = String(path.dropFirst(prefix.count)).split(separator: "/").map(String.init)
        guard let draftIndex = parts.firstIndex(of: ".photo_kit_drafts"),
              draftIndex + 2 < parts.count, let name = parts.last,
              name.lowercased().hasSuffix(isMovie ? ".mp4" : ".jpg") else {
            throw Self.failure("拍摄目标必须是草稿会话内的指定类型文件。")
        }
        var directory = open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Self.ioFailure() }
        do {
            for component in parts.dropLast() {
                let child = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Self.ioFailure() }
                close(directory)
                directory = child
            }
            let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Self.ioFailure() }
            var statValue = stat()
            guard fstat(file, &statValue) == 0 else {
                let error = Self.ioFailure()
                close(file); unlinkat(directory, name, 0)
                throw error
            }
            self.path = path; self.parent = directory; self.descriptor = file
            self.name = name; self.device = statValue.st_dev; self.inode = statValue.st_ino
        } catch {
            close(directory)
            throw error
        }
    }

    func copyMovie(from url: URL) throws -> Int64 {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var size: Int64 = 0
        while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
            try append(data)
            size += Int64(data.count)
        }
        guard size > 0, fsync(descriptor) == 0 else { throw Self.failure("录像文件为空或无法保存。") }
        return size
    }

    func write(_ data: Data) throws {
        try append(data)
        guard fsync(descriptor) == 0 else { throw Self.ioFailure() }
    }

    private func append(_ data: Data) throws {
        guard descriptor >= 0 else { throw Self.failure("拍摄文件已关闭。") }
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw Self.failure("拍摄图片为空。") }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.ioFailure() }
                offset += count
            }
        }
    }

    /// Record the identity of the file actually written by the camera. The
    /// receipt keeps no open files once the Dart session discards its draft.
    func receipt() throws -> Receipt {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size > 0 else { throw Self.ioFailure() }
        return Receipt(path: path, info: info)
    }

    struct Receipt {
        let path: String
        fileprivate let info: stat

        func matches(_ candidate: String) -> Bool {
            var file = stat()
            return lstat(candidate, &file) == 0 && file.st_mode & S_IFMT == S_IFREG &&
                file.st_dev == info.st_dev && file.st_ino == info.st_ino &&
                file.st_size == info.st_size && file.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec &&
                file.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        }
    }

    func discard() {
        // Never remove an unrelated replacement, even if the Dart owner already
        // deleted its session while engine detachment was being processed.
        var current = stat()
        if fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
           current.st_dev == device, current.st_ino == inode {
            unlinkat(parent, name, 0)
        }
        if descriptor >= 0 { close(descriptor); descriptor = -1 }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        close(parent)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "live_photo_kit.capture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func ioFailure() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

/// Pins the finalized camera movie until AVPlayer releases its item. A
/// cancelled preview can safely delete the session files during route teardown.
final class RecordedPlaybackFile {
    let url: URL

    init(cover: CapturePhotoFile.Receipt, movie: CapturePhotoFile.Receipt,
         arguments: [String: Any], root: URL = FileManager.default.temporaryDirectory) throws {
        let original = URL(fileURLWithPath: movie.path)
        guard arguments["assetId"] as? String == original.deletingPathExtension().lastPathComponent,
              arguments["stillPath"] as? String == cover.path,
              arguments["videoPath"] as? String == movie.path,
              cover.matches(cover.path) else { throw Self.unavailable }
        let target = root.appendingPathComponent("LivePhotoRecording-" + UUID().uuidString + ".mp4")
        // Link atomically, then validate the actual player input to avoid a
        // path replacement between validation and opening the player item.
        guard link(movie.path, target.path) == 0 else { throw Self.unavailable }
        guard movie.matches(target.path) else {
            unlink(target.path)
            throw Self.unavailable
        }
        url = target
    }

    deinit { unlink(url.path) }

    private static var unavailable: NSError {
        NSError(domain: "live_photo_kit.capture", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "本次录像草稿已失效。"])
    }
}
