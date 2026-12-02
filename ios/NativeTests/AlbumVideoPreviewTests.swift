import Foundation
import Photos

@main struct AlbumVideoPreviewTests {
    static func main() {
        struct Resource { let type: PHAssetResourceType; let payload: String }
        let rendered = Resource(type: .fullSizeVideo, payload: "trimmed movie")
        let original = Resource(type: .video, payload: "camera original")
        let adjustments = Resource(type: .adjustmentData, payload: "instructions only")
        for resources in [[original, rendered], [rendered, original], [rendered, adjustments]] {
            precondition(AlbumVideoPreviewSource.currentResource(resources, type: { $0.type })?.payload == rendered.payload)
        }
        precondition(AlbumVideoPreviewSource.currentResource([original], type: { $0.type })?.payload == original.payload)
        precondition(AlbumVideoPreviewSource.currentResource([adjustments], type: { $0.type }) == nil)
        print("PASS: album preview resolves rendered edits, original-only and unavailable video resources")
    }
}
