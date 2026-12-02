import 'package:wechat_assets_picker/wechat_assets_picker.dart';

const albumGridPixelEdges = [192, 256, 320, 384, 512, 640, 768];

/// Request a native thumbnail at the cell's physical pixel density. Small
/// viewport changes reuse a size, and even on tablets each image stays bounded.
ThumbnailSize albumGridThumbnailSize(
    double logicalEdge, double devicePixelRatio) {
  final pixels = logicalEdge * devicePixelRatio;
  final edge = albumGridPixelEdges.firstWhere((edge) => edge >= pixels,
      orElse: () => albumGridPixelEdges.last);
  return ThumbnailSize.square(edge);
}
