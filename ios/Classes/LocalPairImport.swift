import Foundation
import CryptoKit
import Darwin
import CoreFoundation

struct LocalPairImportError: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
    static let invalid = Self(code: "invalid_argument", message: "导入文件必须是允许的应用私有目录内的普通文件，且路径中不得包含链接。")
    static let changed = Self(code: "source_changed", message: "导入来源已变化或与预期大小/哈希不符，请重新准备文件。")
    static let full = Self(code: "cache_full", message: "本地预览缓存超过 256 MiB，请关闭其他预览后重试。")
}

struct LocalImportExpectation {
    let sha256: String?
    let bytes: Int64?
    static let none = try! Self(sha256: nil, bytes: nil)
    init(sha256: Any?, bytes: Any?) throws {
        if let raw = sha256 {
            guard let value = raw as? String, value.utf8.count == 64,
                  value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
                throw LocalPairImportError(code: "invalid_argument", message: "预期 SHA-256 必须为 64 位十六进制字符串。")
            }
            self.sha256 = value.lowercased()
        } else { self.sha256 = nil }
        if let raw = bytes {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: number.objCType)),
                  let value = Int64(number.stringValue), value > 0 else {
                throw LocalPairImportError(code: "invalid_argument", message: "预期字节数必须为正整数。")
            }
            self.bytes = value
        } else { self.bytes = nil }
    }
}

struct LocalImportVideoType {
    let fileExtension: String
    var mimeType: String { fileExtension == "mov" ? "video/quicktime" : "video/mp4" }
    init(header: Data) throws {
        guard header.count >= 16, String(data: header[4..<8], encoding: .ascii) == "ftyp" else {
            throw LocalPairImportError(code: "invalid_argument", message: "仅支持 MP4/MOV 本地视频。")
        }
        fileExtension = String(data: header[8..<12], encoding: .ascii) == "qt  " ? "mov" : "mp4"
    }
}

/// Pins every path component below the trusted sandbox home without following
/// links. Only the OS's home alias (e.g. /var -> /private/var) is canonicalized.
/// Used exclusively on the media worker; memory stays bounded to one 64 KiB chunk.
final class LocalImportSource {
    struct Receipt { let bytes: Int64; let sha256: String; let header: Data }
    private let home: URL
    private let components: [String]
    private let fd: Int32
    private let initial: stat
    private let directories: [stat]
    var bytes: Int64 { initial.st_size }

    init(path: String, home: URL = URL(fileURLWithPath: NSHomeDirectory())) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw LocalPairImportError.invalid }
        let rawComponents = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawComponents.contains(".."), !rawComponents.contains(".") else { throw LocalPairImportError.invalid }
        let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL
        let prefixes = [home.standardizedFileURL.path, canonicalHome.path]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0 + "/") }) else { throw LocalPairImportError.invalid }
        let relative = String(path.dropFirst(prefix.count + 1))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(""), parts.count >= 2,
              parts[0] == "Documents" || parts[0] == "tmp" ||
                (parts.count >= 3 && parts[0] == "Library" && ["Application Support", "Caches"].contains(parts[1])) else {
            throw LocalPairImportError.invalid
        }
        self.home = canonicalHome
        components = parts
        let opened = try Self.openPath(home: canonicalHome, components: parts)
        fd = opened.fd; initial = opened.file; directories = opened.directories
    }

    deinit { close(fd) }

    private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode
    }
    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        sameIdentity(lhs, rhs) && lhs.st_size == rhs.st_size &&
        lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
        lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
    func isSameFile(as other: LocalImportSource) -> Bool { Self.sameIdentity(initial, other.initial) }

    private static func openPath(home: URL, components: [String]) throws -> (fd: Int32, file: stat, directories: [stat]) {
        var current = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw errno == ENOENT ? LocalPairImportError.changed : LocalPairImportError.invalid }
        defer { if current >= 0 { close(current) } }
        var parents: [stat] = []
        for (index, part) in components.enumerated() {
            var parent = stat()
            guard fstat(current, &parent) == 0 else { throw LocalPairImportError.invalid }
            parents.append(parent)
            let leaf = index == components.count - 1
            let next = openat(current, part, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (leaf ? 0 : O_DIRECTORY))
            guard next >= 0 else { throw errno == ENOENT ? LocalPairImportError.changed : LocalPairImportError.invalid }
            close(current); current = next
        }
        var info = stat()
        guard fstat(current, &info) == 0 else { throw LocalPairImportError.changed }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LocalPairImportError.invalid }
        guard info.st_size > 0 else { throw LocalPairImportError.changed }
        let pinned = current; current = -1
        return (pinned, info, parents)
    }

    func validate() throws {
        var now = stat()
        guard fstat(fd, &now) == 0, Self.sameFile(initial, now) else { throw LocalPairImportError.changed }
        do {
            let reopened = try Self.openPath(home: home, components: components)
            defer { close(reopened.fd) }
            guard Self.sameFile(initial, reopened.file), directories.count == reopened.directories.count,
                  zip(directories, reopened.directories).allSatisfy({ Self.sameIdentity($0.0, $0.1) }) else { throw LocalPairImportError.changed }
        } catch { throw LocalPairImportError.changed }
    }

    func copy(to target: URL, expected: LocalImportExpectation, maxBytes: Int64) throws -> Receipt {
        try validate()
        guard bytes <= maxBytes else { throw LocalPairImportError.full }
        if let expectedBytes = expected.bytes, expectedBytes != bytes { throw LocalPairImportError.changed }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard output >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var complete = false
        defer { close(output); if !complete { try? FileManager.default.removeItem(at: target) } }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copied: Int64 = 0
        var hash = SHA256()
        var header = Data()
        while copied < bytes {
            let count = pread(fd, &buffer, min(buffer.count, Int(bytes - copied)), off_t(copied))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw LocalPairImportError.changed }
            let chunk = Data(buffer[0..<count])
            hash.update(data: chunk)
            if header.count < 16 { header.append(chunk.prefix(16 - header.count)) }
            try chunk.withUnsafeBytes { data in
                var written = 0
                while written < count {
                    let size = Darwin.write(output, data.baseAddress!.advanced(by: written), count - written)
                    if size < 0 && errno == EINTR { continue }
                    guard size > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    written += size
                }
            }
            copied += Int64(count)
        }
        try validate()
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard expected.sha256 == nil || expected.sha256 == digest else { throw LocalPairImportError.changed }
        complete = true
        return Receipt(bytes: copied, sha256: digest, header: header)
    }
}
