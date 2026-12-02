import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

@main struct CurrentAlbumImageTests {
    static func main() throws {
        let options = CurrentAlbumImageExport.options()
        precondition(options.version == .current && options.deliveryMode == .highQualityFormat && options.isNetworkAccessAllowed)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let draft = root.appendingPathComponent(".photo_kit_drafts/session_sample/current")
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        precondition(CurrentAlbumImageExport.draft(draft.path, home: root) != nil)
        precondition(CurrentAlbumImageExport.draft(root.path, home: root) == nil)
        let alias = draft.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root.deletingLastPathComponent())
        precondition(CurrentAlbumImageExport.draft(alias.path, home: root) == nil)

        let canvas = CGContext(data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 32,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let bytes = NSMutableData()
        let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, canvas.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        precondition(CurrentAlbumImageExport.orientedData(bytes as Data, orientation: .up) == bytes as Data)
        let rotated = CurrentAlbumImageExport.orientedData(bytes as Data, orientation: .right)!
        let image = CGImageSourceCreateWithData(rotated as CFData, nil)!
        let info = CGImageSourceCopyPropertiesAtIndex(image, 0, nil)! as NSDictionary
        precondition((info[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value == CGImagePropertyOrientation.right.rawValue)
        precondition(CurrentAlbumImageExport.orientedData(Data(), orientation: .up) == nil)
        print("PASS: Photos current representation, private draft scope, orientation preservation")
    }
}
