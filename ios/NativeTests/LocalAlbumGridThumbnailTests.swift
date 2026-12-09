import Photos
import UIKit

/// Simulator integration probe. Run only in a disposable Photos library.
enum LocalAlbumGridThumbnailTests {
    enum Failure: Error { case check(String) }
    static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure.check(message) }
    }

    static func image(_ color: UIColor, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    static func isRed(_ image: UIImage) -> Bool {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let cg = image.cgImage else { return false }
        pixel.withUnsafeMutableBytes {
            let ctx = CGContext(data: $0.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel[0] > pixel[1]
    }

    @MainActor static func run() async throws -> [String: Any] {
        let library = PHPhotoLibrary.shared()
        try check(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized, "simulator Photos access")
        let fixtures = [image(.red, size: CGSize(width: 1280, height: 720)),
                        image(.green, size: CGSize(width: 720, height: 1280))]
        var ids: [String] = []
        try await library.performChanges {
            ids = fixtures.compactMap { PHAssetChangeRequest.creationRequestForAsset(from: $0)
                .placeholderForCreatedAsset?.localIdentifier }
        }
        try check(ids.count == 2, "two fixtures")
        let reader = LocalAlbumGridThumbnails()
        // Enqueue all cells before awaiting any single callback. The PhotoKit
        // fetch result is unordered; each callback must match its own asset.
        func wave(_ sequence: [Int], size: Int, fit: Int? = nil) async throws -> [[Int]] {
            let results: [Int: Data] = await withCheckedContinuation { resume in
                var results: [Int: Data] = [:]
                var remaining = sequence.count
                for (position, source) in sequence.enumerated() {
                    reader.read(assetID: ids[source], pixels: size, fitPixels: fit, clientID: position) { bytes in
                        if let bytes { results[position] = bytes }
                        remaining -= 1
                        if remaining == 0 { resume.resume(returning: results) }
                    }
                }
            }
            return try sequence.enumerated().map { position, source in
                guard let bytes = results[position], let photo = UIImage(data: bytes), let cg = photo.cgImage else {
                    throw Failure.check("missing local JPEG for cell \(position)")
                }
                try check(bytes.starts(with: [0xff, 0xd8]), "JPEG format")
                try check(isRed(photo) == (source == 0), "callback asset identity")
                if let fit {
                    let expected = source == 0 ? [fit, size] : [size, fit]
                    try check(abs(cg.width - expected[0]) <= 1 && abs(cg.height - expected[1]) <= 1,
                              "fit by short edge, actual \(cg.width)x\(cg.height), expected \(expected)")
                } else {
                    try check(min(cg.width, cg.height) >= size && max(cg.width,cg.height) <= size + 1, "exact square \(cg.width)x\(cg.height)")
                }
                return [cg.width, cg.height]
            }
        }
        let first = try await wave((0..<20).map { $0 % 2 }, size: 320)
        let later = try await wave([1, 0, 1, 1], size: 512)
        let fit = try await wave([0, 1], size: 320, fit: 569)
        let missing: Data? = await withCheckedContinuation { resume in
            reader.read(assetID: UUID().uuidString + "/L0/001", pixels: 320) { resume.resume(returning: $0) }
        }
        try check(missing == nil, "missing asset falls back")
        var cancelled = 0
        for index in 0..<100 {
            reader.read(assetID: ids[index % 2], pixels: 320, clientID: index) { bytes in
                if bytes == nil { cancelled += 1 }
            }
            reader.cancel(clientID: index)
        }
        try check(cancelled == 100, "every unmounted cell completed exactly once")
        var disposed = 0
        for index in 0..<16 {
            reader.read(assetID: ids[index % 2], pixels: 768, clientID: index) { bytes in
                if bytes == nil { disposed += 1 }
            }
        }
        reader.dispose()
        try await Task.sleep(nanoseconds: 30_000_000)
        try check(disposed == 16 && cancelled == 100, "late callbacks after disposal")
        return ["firstVisibleCells": first.count, "firstPixels": first.first ?? [],
                "laterCells": later.count, "laterPixels": later.first ?? [], "fitPixels": fit,
                "cancelled": cancelled, "disposed": disposed, "missingFallsBack": true]
    }
}

@main final class GridThumbnailTestApp: UIResponder, UIApplicationDelegate {}

@objc(GridThumbnailTestScene)
final class GridThumbnailTestScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        Task {
            let report: [String: Any]
            do { report = try await LocalAlbumGridThumbnailTests.run().merging(["ok": true]) { a, _ in a } }
            catch { report = ["ok": false, "error": String(describing: error)] }
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            do {
                try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
                    .write(to: documents.appendingPathComponent("result.json"), options: .atomic)
            } catch {
                NSLog("Failed to write thumbnail test result: %@", String(describing: error))
            }
        }
    }
}
