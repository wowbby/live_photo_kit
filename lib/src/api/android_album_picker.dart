import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../media/media_bridge.dart';
import '../media/media_asset.dart';
import '../media/photo_submission.dart';
import '../media/photo_edit.dart';
import '../ui/media_style.dart';
import '../ui/album_route.dart';
import '../ui/photo_editor_screen.dart';
import 'photo_picker.dart' show PhotoKitErrorCode, PhotoKitException;
import 'video_asset_picker.dart' show VideoAlbumDelegate;

/// Select a MediaStore identifier without exporting a cover or copying a movie.
Future<String?> pickAndroidVideoAssetId(BuildContext context,
    {int? maxBytes,
    bool embeddedInHostRoute = false,
    required Future<String?> Function(String id) validate,
    AssetPickerDelegate? delegate}) async {
  const permission = PermissionRequestOption(
      androidPermission:
          AndroidPermission(type: RequestType.video, mediaLocation: false));
  // MediaStore.MediaColumns.SIZE and DATE_MODIFIED are SQLite column names.
  List<AssetEntity>? assets;
  try {
    final picker = delegate ??
        VideoAlbumDelegate(embeddedInHostRoute, usePlatformPlayer: true);
    assets = await picker.pickAssets(context,
        useRootNavigator: false,
        pageRouteBuilder: embeddedInHostRoute ? embeddedAlbumRoute : null,
        permissionRequestOption: permission,
        pickerConfig: AssetPickerConfig(
          requestType: RequestType.video,
          maxAssets: 1,
          pickerTheme: MediaStyle.theme,
          filterOptions: CustomFilter.sql(
              where: maxBytes == null
                  ? 'media_type = 3'
                  : 'media_type = 3 AND _size <= $maxBytes',
              orderBy: [OrderByItem.desc('date_modified')]),
          selectPredicate: (pickerContext, asset, isSelected) async {
            if (isSelected) return true;
            String? message;
            try {
              message = await validate(asset.id);
            } catch (error) {
              message =
                  error is PhotoKitException ? error.message : '无法读取所选视频。';
            }
            if (message == null) return true;
            if (pickerContext.mounted) {
              ScaffoldMessenger.of(pickerContext)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(content: Text(message)));
            }
            return false;
          },
        ));
  } on StateError {
    throw const PhotoKitException(
        PhotoKitErrorCode.permissionDenied, '未获得视频访问权限。');
  }
  return assets == null || assets.isEmpty ? null : assets.single.id;
}

/// Apply the component editor in selection order. Cancelling leaves the underlying picker open.
Future<List<SelectedAsset>?> confirmAndroidImageCrops(BuildContext context,
    MediaBridge bridge, List<SelectedAsset> selection) async {
  final updated = <SelectedAsset>[];
  for (final asset in selection) {
    if (asset.edit != null || asset.isKnownVideo) {
      updated.add(asset);
      continue;
    }
    final original = asset.capture ?? await bridge.inspect(asset.id);
    if (!context.mounted) return null;
    final edited = await _crop(context, bridge, asset, original);
    if (edited == null) return null;
    updated.add(edited);
  }
  return updated;
}

/// Use the inspected submission snapshot. Android Motion Photos and OHOS
/// moving photos can have an ordinary image thumbnail and no Dart type hint.
Future<List<PreparedPhoto>?> confirmStillPhotoCrops(BuildContext context,
    MediaBridge bridge, List<PreparedPhoto> photos) async {
  final updated = List.of(photos);
  for (final (index, photo) in photos.indexed) {
    if (photo.selected.displaysStatic || photo.media.format != 'still') {
      continue;
    }
    bridge.preparation.checkCancelled();
    if (!context.mounted) return null;
    final edited = await _crop(context, bridge, photo.selected, photo.media,
        startInCropMode: true);
    if (edited == null) return null;
    updated[index] = PreparedPhoto(selected: edited, media: photo.media);
  }
  return updated;
}

Future<SelectedAsset?> _crop(BuildContext context, MediaBridge bridge,
    SelectedAsset asset, MediaAsset original,
    {bool startInCropMode = false}) async {
  final edit = await Navigator.of(context).push<PhotoEditResult>(
      MaterialPageRoute(
          builder: (_) => PhotoEditorScreen(
              bridge: bridge,
              selected: asset,
              original: original,
              startInCropMode: startInCropMode)));
  if (!context.mounted || edit == null) return null;
  if (edit.sourceAssetId != asset.id) throw StateError('编辑副本与原照片不匹配。');
  return asset.withEdit(edit);
}
