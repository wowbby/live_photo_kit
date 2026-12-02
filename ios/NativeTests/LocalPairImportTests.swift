import Foundation
import CryptoKit
import Darwin

@main struct LocalPairImportTests {
    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        for dir in ["Documents", "Library/Application Support", "Library/Caches", "tmp", "Library/Preferences"] {
            try fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let bytes = Data((0..<200_000).map { UInt8($0 % 251) })
        let original = home.appendingPathComponent("Documents/photo.bin")
        try bytes.write(to: original)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        func rejects(_ expected: String, _ name: String, _ action: () throws -> Void) {
            do { try action(); fatalError("FAIL: \(name) accepted") }
            catch let error as LocalPairImportError { precondition(error.code == expected, "\(name): \(error.code)") }
            catch { fatalError("\(name): \(error)") }
        }
        for argument: Any in [true, "123", -1, 1.5, NSNumber(value: UInt64.max)] {
            rejects("invalid_argument", "malformed bytes") { _ = try LocalImportExpectation(sha256: nil, bytes: argument) }
        }
        rejects("invalid_argument", "malformed hash") { _ = try LocalImportExpectation(sha256: "zz", bytes: nil) }
        rejects("source_changed", "initial missing source") {
            _ = try LocalImportSource(path: home.appendingPathComponent("Documents/missing").path, home: home)
        }
        rejects("source_changed", "initial missing parent") {
            _ = try LocalImportSource(path: home.appendingPathComponent("Documents/missing/file").path, home: home)
        }
        let empty = home.appendingPathComponent("Documents/empty")
        try Data().write(to: empty)
        rejects("source_changed", "initial empty source") { _ = try LocalImportSource(path: empty.path, home: home) }
        let dangling = home.appendingPathComponent("Documents/dangling")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: home.appendingPathComponent("Documents/absent"))
        rejects("invalid_argument", "dangling link denied") { _ = try LocalImportSource(path: dangling.path, home: home) }
        let expected = try LocalImportExpectation(sha256: digest.uppercased(), bytes: bytes.count)
        let source = try LocalImportSource(path: original.path, home: home)
        let output = home.appendingPathComponent("tmp/copy")
        let receipt = try source.copy(to: output, expected: expected, maxBytes: 256 * 1024 * 1024)
        precondition(receipt.sha256 == digest && receipt.bytes == bytes.count)
        let copied = try Data(contentsOf: output)
        precondition(copied == bytes)
        try fm.removeItem(at: output)
        rejects("source_changed", "hash mismatch") {
            _ = try source.copy(to: output, expected: LocalImportExpectation(sha256: String(repeating: "0", count: 64), bytes: nil), maxBytes: 256 * 1024 * 1024)
        }
        precondition(!fm.fileExists(atPath: output.path))
        rejects("cache_full", "bounded copy") { _ = try source.copy(to: output, expected: .none, maxBytes: 1) }
        let prefs = home.appendingPathComponent("Library/Preferences/secret")
        try bytes.write(to: prefs)
        rejects("invalid_argument", "preferences denied") { _ = try LocalImportSource(path: prefs.path, home: home) }
        let link = home.appendingPathComponent("Documents/alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("tmp"))
        try bytes.write(to: home.appendingPathComponent("tmp/other"))
        rejects("invalid_argument", "ancestor link denied") { _ = try LocalImportSource(path: link.appendingPathComponent("other").path, home: home) }
        let leaf = home.appendingPathComponent("Documents/leaf")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: original)
        rejects("invalid_argument", "leaf link denied") { _ = try LocalImportSource(path: leaf.path, home: home) }
        rejects("invalid_argument", "dot traversal denied") { _ = try LocalImportSource(path: home.path + "/Documents/../tmp/other", home: home) }
        for dir in ["Documents", "Library/Application Support", "Library/Caches", "tmp"] {
            let path = home.appendingPathComponent(dir).appendingPathComponent("allowed")
            try bytes.write(to: path)
            _ = try LocalImportSource(path: path.path, home: home)
        }
        // The trusted home may have the OS /var alias; descendants may not.
        let aliasHome = URL(fileURLWithPath: home.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        _ = try LocalImportSource(path: aliasHome.appendingPathComponent("Documents/photo.bin").path, home: aliasHome)
        rejects("source_changed", "expected byte mismatch") {
            _ = try source.copy(to: output, expected: LocalImportExpectation(sha256: nil, bytes: bytes.count + 1), maxBytes: 256 * 1024 * 1024)
        }
        let rootLinkHome = home.appendingPathComponent("root-link-home")
        try fm.createDirectory(at: rootLinkHome, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: rootLinkHome.appendingPathComponent("Documents"), withDestinationURL: home.appendingPathComponent("Documents"))
        rejects("invalid_argument", "root directory link denied") {
            _ = try LocalImportSource(path: rootLinkHome.appendingPathComponent("Documents/photo.bin").path, home: rootLinkHome)
        }
        let hardlink = home.appendingPathComponent("Documents/hardlink")
        try fm.linkItem(at: original, to: hardlink)
        let sameBytes = try LocalImportSource(path: hardlink.path, home: home)
        let identical = try LocalImportSource(path: original.path, home: home)
        precondition(identical.isSameFile(as: sameBytes))
        try fm.removeItem(at: hardlink)
        let nested = home.appendingPathComponent("Documents/nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try bytes.write(to: nested.appendingPathComponent("file"))
        let nestedSource = try LocalImportSource(path: nested.appendingPathComponent("file").path, home: home)
        let oldNested = home.appendingPathComponent("Documents/old-nested")
        try fm.moveItem(at: nested, to: oldNested)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.linkItem(at: oldNested.appendingPathComponent("file"), to: nested.appendingPathComponent("file"))
        rejects("source_changed", "parent directory replaced") {
            _ = try nestedSource.copy(to: output, expected: .none, maxBytes: 256 * 1024 * 1024)
        }
        // A pinned descriptor cannot silently switch to a replacement path.
        let replaced = try LocalImportSource(path: original.path, home: home)
        try fm.removeItem(at: original)
        try bytes.write(to: original)
        rejects("source_changed", "path replaced after pin") { _ = try replaced.copy(to: output, expected: .none, maxBytes: 256 * 1024 * 1024) }
        let changed = try LocalImportSource(path: original.path, home: home)
        let writer = try FileHandle(forWritingTo: original)
        try writer.write(contentsOf: Data([255]))
        try writer.close()
        rejects("source_changed", "in-place change after pin") { _ = try changed.copy(to: output, expected: .none, maxBytes: 256 * 1024 * 1024) }
        for (brand, ext) in [("isom", "mp4"), ("qt  ", "mov")] {
            let header = Data([0, 0, 0, 24]) + Data("ftyp".utf8) + Data(brand.utf8) + Data([0, 0, 0, 0])
            let type = try LocalImportVideoType(header: header)
            precondition(type.fileExtension == ext)
        }
        rejects("invalid_argument", "bad movie signature") { _ = try LocalImportVideoType(header: Data("not a movie".utf8)) }
        print("PASS: strict local import roots, expectations, pinned source, streaming digest, cleanup and container naming")
    }
}
