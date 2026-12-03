part of 'photo_picker.dart';

/// The original Photos URI and, when edited, the replacement PNG.
class OhosAlbumImage {
  const OhosAlbumImage._(this.sourceId, this.editedFile, this.originalSelected);
  final String sourceId;
  final PhotoFile? editedFile;
  final bool originalSelected;
  bool get isEdited => editedFile != null;
}

Future<bool> pickOhosHostImages(BuildContext context,
    {required MediaBridge bridge,
    required PhotoPickerOptions options,
    required Future<void> Function(List<OhosAlbumImage>) onConfirm}) async {
  _validateOptions(options);
  if (bridge.platform != 'ohos' ||
      options.ohosAlbumRequestId?.isNotEmpty != true ||
      options.maxCount > 500 ||
      options.albumMode != PhotoMediaMode.photoOnly ||
      (options.requireCropOnConfirm && !options.allowEditing) ||
      options.enableCamera) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '图片选择参数无效。');
  }
  final root = await bridge.exportDirectory();
  final session =
      await EditDraftStore(Directory(p.join(root.path, '.photo_kit_drafts')))
          .createSession();
  Future<void>? pending;
  bool closed = false;
  try {
    return await bridge.withEditDirectory(session.directory, () async {
      if (!context.mounted) return false;
      Future<void> confirm(List<SelectedAsset> assets) async {
        if (assets.isEmpty ||
            assets.length > options.maxCount ||
            assets.map((asset) => asset.id).toSet().length != assets.length ||
            assets
                .any((asset) => !asset.id.startsWith('file://media/Photo/'))) {
          throw const PhotoKitException(
              PhotoKitErrorCode.invalidArgument, '系统相册选择无效。');
        }
        if (options.requireCropOnConfirm) {
          final edited = await android_album.confirmAndroidImageCrops(
              context, bridge, assets);
          if (edited == null) throw const PhotoPreparationCancelled();
          assets = edited;
        }
        final images = <OhosAlbumImage>[];
        for (final asset in assets) {
          PhotoFile? file;
          final edit = asset.edit;
          if (edit != null) {
            if (!options.allowEditing ||
                edit.sourceAssetId != asset.id ||
                !p.isWithin(session.directory.path, edit.path) ||
                await FileSystemEntity.type(edit.path, followLinks: false) !=
                    FileSystemEntityType.file ||
                edit.bytes < 1 ||
                await File(edit.path).length() != edit.bytes) {
              throw const PhotoKitException(
                  PhotoKitErrorCode.sourceUnavailable, '编辑图片已失效，请重新编辑。');
            }
            file = PhotoFile._(
                path: edit.path,
                name: p.basename(edit.path),
                mimeType: 'image/png',
                bytes: edit.bytes,
                role: PhotoFileRole.image,
                isOriginal: false);
          }
          images.add(OhosAlbumImage._(asset.id, file, bridge.originalSelected));
        }
        if (closed || !context.mounted) throw const PhotoPreparationCancelled();
        await onConfirm(List.unmodifiable(images));
      }

      final selected = await bridge.pick(context, const [],
          maxAssets: options.maxCount,
          completionLabel: options.confirmText,
          onConfirm: (assets) => pending = confirm(assets));
      return selected != null && selected.isNotEmpty;
    }, options: options);
  } catch (error) {
    throw _kitError(error);
  } finally {
    closed = true;
    // Navigation can dispose the route while the host is staging the edited file.
    try {
      await pending;
    } catch (_) {/* The selection screen handles confirmation errors. */}
    await session.release();
  }
}
