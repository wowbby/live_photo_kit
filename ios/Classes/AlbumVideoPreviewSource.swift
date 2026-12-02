import Foundation
import Photos

/// Owns a temporary, cancellable read for a single album preview.
final class AlbumVideoPreviewSource {
    private let resource: PHAssetResource
    private let url: URL
    private let queue = DispatchQueue(label: "live_photo_kit.albumVideoPreview")
    private var handle: FileHandle?
    private var writeError: Error?
    private var request: PHAssetResourceDataRequestID?

    /// A rendered Photos edit supersedes the camera original. Do not play a discarded original on read failure.
    static func currentResource<T>(_ resources: [T], type: (T) -> PHAssetResourceType) -> T? {
        resources.last { type($0) == .fullSizeVideo } ?? resources.last { type($0) == .video }
    }

    init?(identifier: String) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              asset.mediaType == .video,
              let selected = Self.currentResource(PHAssetResource.assetResources(for: asset), type: { $0.type }) else { return nil }
        resource = selected
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: url) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        handle = writer
    }

    func read(_ completion: @escaping (URL?) -> Void) {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        request = PHAssetResourceManager.default().requestData(for: resource, options: options) { [self] data in
            queue.sync {
                guard let handle = handle, writeError == nil else { return }
                do { try handle.write(contentsOf: data) } catch { writeError = error }
            }
        } completionHandler: { [self] error in
            queue.async { [self] in
                let hasData = (try? handle?.offset()) ?? 0
                do { try handle?.close() } catch { writeError = error }
                handle = nil
                let readable = error == nil && writeError == nil && hasData > 0
                DispatchQueue.main.async { [self] in
                    request = nil
                    completion(readable ? url : nil)
                }
            }
        }
    }

    func dispose() {
        if let id = request { PHAssetResourceManager.default().cancelDataRequest(id); request = nil }
        queue.async { [self] in
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: url)
        }
    }
}
