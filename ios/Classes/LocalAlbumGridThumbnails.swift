import Photos
import UIKit

/// A local-only probe for mounted album cells. Cloud and unavailable assets
/// are left to the caller's normal progress/retry UI.
final class LocalAlbumGridThumbnails {
    private final class Request {
        let token = UUID()
        let clientID: Int?
        let assetID: String
        let pixels: Int
        let fitPixels: Int?
        let completion: (Data?) -> Void
        var imageRequest = PHInvalidImageRequestID
        var waitingForPhoto = false
        var encoding: Operation?

        init(assetID: String, pixels: Int, fitPixels: Int?, clientID: Int?, completion: @escaping (Data?) -> Void) {
            self.assetID = assetID
            self.pixels = pixels
            self.fitPixels = fitPixels
            self.clientID = clientID
            self.completion = completion
        }
    }

    private let manager = PHImageManager.default()
    private let lookup = DispatchQueue(label: "live_photo_kit.grid.assets", qos: .userInitiated)
    private let encoders: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 3
        return queue
    }()

    // The main queue owns all mutable state. PHAssets only live for this batch
    // so edits, deletions and changes to limited access are seen on later reads.
    private var requests: [UUID: Request] = [:]
    private var clients: [Int: UUID] = [:]
    private var waiting: [Request] = []
    private var running: Set<UUID> = []
    private var scheduled = false
    private var lookupPending = false
    private var preferRecent = false
    private var disposed = false

    func read(assetID: String, pixels: Int, fitPixels: Int? = nil, clientID: Int? = nil, completion: @escaping (Data?) -> Void) {
        guard !disposed, !assetID.isEmpty, (1...768).contains(pixels) else {
            completion(nil)
            return
        }
        if let clientID { cancel(clientID: clientID) }
        let fitEdge = fitPixels.flatMap { (pixels...min(3 * pixels, 2048)).contains($0) ? $0 : nil }
        let request = Request(assetID: assetID, pixels: pixels, fitPixels: fitEdge, clientID: clientID, completion: completion)
        requests[request.token] = request
        if let clientID { clients[clientID] = request.token }
        waiting.append(request)
        // Backstop for callers without cell cancellation. Fast scrolling must
        // not keep an unbounded queue of obsolete offscreen image requests.
        if waiting.count > 72 { stop(waiting.removeFirst()) }
        schedule()
    }

    func cancel(clientID: Int) {
        guard let key = clients[clientID], let request = requests[key] else { return }
        if !running.contains(key) { waiting.removeAll { $0.token == key } }
        preferRecent = !waiting.isEmpty
        stop(request)
    }

    private func schedule() {
        guard !disposed, !scheduled, !lookupPending, !waiting.isEmpty, running.count < 12 else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
            self?.fetchPending()
        }
    }

    private func fetchPending() {
        scheduled = false
        let count = min(12 - running.count, waiting.count)
        guard !disposed, count > 0 else { return }
        let batch: [Request]
        if preferRecent && waiting.count > 36 {
            // The newest mounted cells normally belong to the incoming viewport.
            batch = Array(waiting.suffix(count))
            waiting.removeLast(count)
        } else {
            batch = Array(waiting.prefix(count))
            waiting.removeFirst(count)
        }
        if waiting.isEmpty { preferRecent = false }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else {
            batch.forEach { finish($0, data: nil) }
            return
        }
        lookupPending = true
        running.formUnion(batch.map(\.token))
        let ids = Array(Set(batch.map(\.assetID)))
        lookup.async { [weak self] in
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            var index: [String: PHAsset] = [:]
            fetched.enumerateObjects { asset, _, _ in index[asset.localIdentifier] = asset }
            let assets = index
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.disposed else { return }
                self.lookupPending = false
                for request in batch where self.requests[request.token] != nil {
                    if let asset = assets[request.assetID], asset.mediaType == .image || asset.mediaType == .video {
                        self.load(asset, request: request)
                    } else {
                        self.finish(request, data: nil)
                    }
                }
                self.schedule()
                let tokens = batch.map(\.token)
                // An unresponsive local Photos request yields to the normal
                // cloud path. Never time out a completed or recycled cell.
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    guard let self else { return }
                    for token in tokens {
                        if let request = self.requests[token], request.waitingForPhoto { self.stop(request) }
                    }
                }
            }
        }
    }

    private func load(_ asset: PHAsset, request: Request) {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = false
        request.waitingForPhoto = true
        let edge = request.fitPixels ?? request.pixels
        let size = CGSize(width: edge, height: edge)
        let mode: PHImageContentMode = request.fitPixels == nil ? .aspectFill : .aspectFit
        request.imageRequest = manager.requestImage(for: asset, targetSize: size, contentMode: mode,
                                                    options: options) { [weak self, weak request] image, info in
            DispatchQueue.main.async {
                guard let self, let request, self.requests[request.token] != nil, request.waitingForPhoto else { return }
                let degraded = (info?[PHImageResultIsDegradedKey] as? NSNumber)?.boolValue == true
                let cancelled = (info?[PHImageCancelledKey] as? NSNumber)?.boolValue == true
                let inCloud = (info?[PHImageResultIsInCloudKey] as? NSNumber)?.boolValue == true
                guard info?[PHImageErrorKey] == nil, !cancelled, !(degraded && inCloud) else {
                    self.finish(request, data: nil)
                    return
                }
                guard !degraded else { return }
                request.waitingForPhoto = false
                guard let image else { self.finish(request, data: nil); return }
                let encode = BlockOperation { [weak self, weak request] in
                    let data = autoreleasepool { image.jpegData(compressionQuality: 0.9) }
                    DispatchQueue.main.async { [weak self, weak request] in
                        if let request { self?.finish(request, data: data) }
                    }
                }
                request.encoding = encode
                self.encoders.addOperation(encode)
            }
        }
    }

    private func stop(_ request: Request) {
        if request.waitingForPhoto && request.imageRequest != PHInvalidImageRequestID {
            manager.cancelImageRequest(request.imageRequest)
        }
        request.encoding?.cancel()
        finish(request, data: nil)
    }

    private func finish(_ request: Request, data: Data?) {
        guard requests.removeValue(forKey: request.token) != nil else { return }
        if let clientID = request.clientID { clients.removeValue(forKey: clientID) }
        running.remove(request.token)
        request.encoding = nil
        request.completion(data)
        schedule()
    }

    func dispose() {
        disposed = true
        waiting.removeAll()
        for request in Array(requests.values) { stop(request) }
    }
}
