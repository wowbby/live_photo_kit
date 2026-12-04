part of 'photo_picker.dart';

Future<PhotoPickerResult> _reviewPhotos(BuildContext context,
    {required List<PhotoItem> items,
    required int initialIndex,
    required bool allowDoodle,
    required bool allowText,
    required String confirmText}) async {
  final selection = List<PhotoItem>.unmodifiable(items);
  if (selection.isEmpty ||
      initialIndex < 0 ||
      initialIndex >= selection.length ||
      confirmText.trim().isEmpty ||
      selection.map((item) => item.sourceId).toSet().length !=
          selection.length) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '复核照片不能为空或重复，起始位置必须有效，确认文案不能为空。');
  }
  for (final item in selection) {
    if (!item.isTemporary || item._selected == null || item._bridge == null) {
      throw PhotoKitException(
          PhotoKitErrorCode.sourceUnavailable, '持久化照片包可用于展示和上传；重新编辑需从相册重新选择。',
          assetId: item.sourceId);
    }
  }
  final bridge = selection.first._bridge!;
  if (selection.any((item) => !identical(item._bridge, bridge))) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '复核照片必须来自同一媒体会话。');
  }
  // openPhotoPicker borrows each lifetime synchronously before its first I/O.
  return openPhotoPicker(context,
      bridge: bridge,
      options: PhotoPickerOptions(
          maxCount: selection.length,
          allowDoodle: allowDoodle,
          allowText: allowText,
          allowExtendedLimits: selection.length > 9,
          confirmText: confirmText),
      initialSelection: selection,
      reviewInitialIndex: initialIndex);
}

Future<List<SelectedAsset>?> _openReviewRoute(BuildContext context,
    {required MediaBridge bridge,
    required List<SelectedAsset> selected,
    required int initialIndex,
    required String completionLabel,
    required Future<void> Function(List<SelectedAsset>) onConfirm}) async {
  if (!context.mounted) return null;
  return Navigator.of(context).push<List<SelectedAsset>>(MaterialPageRoute(
      builder: (routeContext) => PhotoPreviewScreen(
            bridge: bridge,
            assets: selected,
            initialSelection: selected,
            initialIndex: initialIndex,
            maxSelection: selected.length,
            completionLabel: completionLabel,
            // The screen stores immutable SelectedAsset replacements privately.
            // Enabling edits does not mutate the old public result.
            onEdited: (_) {},
            onComplete: onConfirm,
            onConfirmed: (assets) => Navigator.of(routeContext).pop(assets),
          )));
}

/// A finished picker clears its capture lookup. Keep captured originals usable
/// while directing edits, album reads and native playback to the owning bridge.
class _ReviewMediaBridge extends MediaBridge {
  _ReviewMediaBridge(this.source, this.captures);
  final MediaBridge source;
  final Map<String, MediaAsset> captures;

  @override
  String get platform => source.platform;
  @override
  PhotoPickerOptions get options => source.options;
  @override
  PhotoPreparation get preparation => source.preparation;
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) =>
      captures.containsKey(id)
          ? Future.value(captures[id]!)
          : source.inspect(id, refresh: refresh);
  @override
  Future<MediaAsset> inspectForSubmission(String id) =>
      captures.containsKey(id) ? inspect(id) : source.inspectForSubmission(id);
  @override
  Future<Directory> editDirectory() => source.editDirectory();
  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      source.buildInlinePreview(asset,
          onReady: onReady, onCompleted: onCompleted, onError: onError);
}
