import 'media_asset.dart';
import 'media_bridge.dart';

class PreparedPhoto {
  const PreparedPhoto({required this.selected, required this.media});

  final SelectedAsset selected;
  final MediaAsset media;
}
