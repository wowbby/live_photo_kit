import Foundation

@main
struct CapturePhotoFileTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("capture-test-\(UUID().uuidString)")
        let session = root.appendingPathComponent(".photo_kit_drafts/session")
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var count = 0
        func rejects(_ path: String) {
            do {
                let output = try CapturePhotoFile(path: path, appRoot: root)
                output.discard()
                fatalError("Accepted invalid capture target: \(path)")
            } catch { count += 1 }
        }
        rejects("relative.jpg")
        rejects(root.path + "-other/.photo_kit_drafts/session/photo.jpg")
        rejects(session.path + "/../photo.jpg")
        rejects(root.appendingPathComponent("unmanaged.jpg").path)
        rejects(session.appendingPathComponent("photo.png").path)
        rejects(root.appendingPathComponent(".photo_kit_drafts/missing/photo.jpg").path)
        let existing = session.appendingPathComponent("existing.jpg")
        try Data([9]).write(to: existing)
        rejects(existing.path)
        precondition((try? Data(contentsOf: existing)) == Data([9]))
        let link = session.appendingPathComponent("link.jpg")
        try fm.createSymbolicLink(at: link, withDestinationURL: existing)
        rejects(link.path)
        let linkedDirectory = root.appendingPathComponent(".photo_kit_drafts/linked")
        try fm.createSymbolicLink(at: linkedDirectory, withDestinationURL: session)
        rejects(linkedDirectory.appendingPathComponent("photo.jpg").path)
        let captured = session.appendingPathComponent("captured.jpg")
        let output = try CapturePhotoFile(path: captured.path, appRoot: root)
        try output.write(Data([1, 2, 3]))
        precondition((try? Data(contentsOf: captured)) == Data([1, 2, 3]))
        output.discard(); output.discard()
        precondition(!fm.fileExists(atPath: captured.path))
        count += 1
        let replaced = session.appendingPathComponent("replaced.jpg")
        let held = try CapturePhotoFile(path: replaced.path, appRoot: root)
        try fm.removeItem(at: replaced)
        try Data([7]).write(to: replaced)
        held.discard()
        precondition((try? Data(contentsOf: replaced)) == Data([7]))
        count += 1
        let removed = session.appendingPathComponent("removed.jpg")
        let detached = try CapturePhotoFile(path: removed.path, appRoot: root)
        try fm.removeItem(at: removed)
        try detached.write(Data([4]))
        detached.discard()
        precondition(!fm.fileExists(atPath: removed.path))
        count += 1
        let source = root.appendingPathComponent("movie-source")
        let bytes = Data(repeating: 0x57, count: 700_000)
        try bytes.write(to: source)
        let movieFile = session.appendingPathComponent("captured.mp4")
        rejects(movieFile.path)
        let movie = try CapturePhotoFile(path: movieFile.path, isMovie: true, appRoot: root)
        let copied = try movie.copyMovie(from: source)
        precondition(copied == bytes.count && (try? Data(contentsOf: movieFile)) == bytes)
        let poster = try CapturePhotoFile(path: captured.path, appRoot: root)
        try poster.write(Data([8]))
        let coverReceipt = try poster.receipt()
        let movieReceipt = try movie.receipt()
        var args: [String: Any] = ["assetId": "captured", "stillPath": captured.path, "videoPath": movieFile.path]
        var pin: RecordedPlaybackFile? = try RecordedPlaybackFile(cover: coverReceipt, movie: movieReceipt, arguments: args, root: root)
        let pinnedPath = pin!.url
        args["assetId"] = "other"
        precondition((try? RecordedPlaybackFile(cover: coverReceipt, movie: movieReceipt, arguments: args, root: root)) == nil)
        args["assetId"] = "captured"
        try fm.removeItem(at: movieFile)
        try Data(repeating: 0x72, count: bytes.count).write(to: movieFile)
        precondition((try? RecordedPlaybackFile(cover: coverReceipt, movie: movieReceipt, arguments: args, root: root)) == nil)
        precondition((try? Data(contentsOf: pinnedPath)) == bytes)
        pin = nil
        precondition(!fm.fileExists(atPath: pinnedPath.path))
        try fm.removeItem(at: movieFile)
        poster.discard()
        movie.discard()
        precondition(!fm.fileExists(atPath: movieFile.path))
        count += 1
        print("PASS: \(count) capture destination / cancellation scenarios")
    }
}
