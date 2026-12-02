import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Writes Photos' current full-resolution still, including system edits, into a caller-owned draft.
final class CurrentAlbumImageExport {
    private let queue = DispatchQueue(label: "live_photo_kit.current_image", qos: .userInitiated)
    private var reads: [UUID: PHImageRequestID] = [:]
    private var disposed = false

    static func draft(_ path: String, home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> URL? {
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let root = home.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parts = directory.pathComponents
        guard parts.starts(with: root), let marker = parts.dropFirst(root.count).firstIndex(of: ".photo_kit_drafts"),
              marker + 2 < parts.count, parts[marker + 1].hasPrefix("session_"),
              !path.split(separator: "/").contains("..") else { return nil }
        return directory
    }

    static func options() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return options
    }

    /// Photos supplies the display orientation separately. Preserve bytes when it is already
    /// embedded, and update the container metadata without recompressing the image otherwise.
    static func orientedData(_ data: Data, orientation: CGImagePropertyOrientation) -> Data? {
        guard let photo = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(photo) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(photo, 0, nil) as? [CFString: Any]
        if (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1 == orientation.rawValue { return data }
        let updated = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(updated, type, 1, nil),
              CGImageDestinationCopyImageSource(writer, photo, [kCGImageDestinationOrientation: orientation.rawValue] as CFDictionary, nil)
        else { return nil }
        return updated as Data
    }

    func read(id: String, directory: String, completion: @escaping ([String: Any]?) -> Void) {
        queue.async {
            guard !self.disposed, let folder = Self.draft(directory),
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
                  asset.mediaType == .image else { DispatchQueue.main.async { completion(nil) }; return }
            let token = UUID()
            let manager = PHImageManager.default()
            self.reads[token] = manager.requestImageDataAndOrientation(for: asset, options: Self.options()) { data, identifier, orientation, info in
                self.queue.async {
                    guard self.reads[token] != nil else { return }
                    if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                    self.reads.removeValue(forKey: token)
                    var value: [String: Any]?
                    if info?[PHImageCancelledKey] as? Bool != true, info?[PHImageErrorKey] == nil,
                       let source = data, let data = Self.orientedData(source, orientation: orientation), let identifier = identifier,
                       let type = UTType(identifier), type.conforms(to: .image),
                       let ext = type.preferredFilenameExtension, let mime = type.preferredMIMEType,
                       Self.draft(directory) == folder {
                        let path = folder.appendingPathComponent(token.uuidString).appendingPathExtension(ext)
                        do {
                            try data.write(to: path, options: .withoutOverwriting)
                            value = ["path": path.path, "name": path.lastPathComponent, "mimeType": mime, "bytes": data.count]
                        } catch { value = nil }
                    }
                    let result = value
                    DispatchQueue.main.async { completion(result) }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 120) {
                guard let request = self.reads.removeValue(forKey: token) else { return }
                manager.cancelImageRequest(request)
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    func dispose() {
        queue.async {
            self.disposed = true
            self.reads.values.forEach { PHImageManager.default().cancelImageRequest($0) }
            self.reads.removeAll()
        }
    }
}
