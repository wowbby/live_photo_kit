part of 'photo_picker.dart';

/// Read-only preview without exposing album entities or internal screens.
class PhotoPreview {
  PhotoPreview._();

  /// Uses the exact snapshot from a live picker result and retains it until back.
  /// Persisted still items are also supported without album authorization.
  /// Persisted live pairs are imported lazily without album authorization.
  static Future<void> open(BuildContext context,
      {required List<PhotoItem> items, int initialIndex = 0}) async {
    items = List.unmodifiable(items);
    final borrowed = <_DraftBorrow>[];
    final portable = PortablePreviewBridge();
    try {
      if (items.isEmpty ||
          initialIndex < 0 ||
          initialIndex >= items.length ||
          items.map((item) => item.sourceId).toSet().length != items.length) {
        throw const PhotoKitException(
            PhotoKitErrorCode.invalidArgument, '预览照片不能为空、重复，起始位置必须有效。');
      }
      for (final owner in items
          .map((item) => item._lifetime)
          .whereType<_ResultLifetime>()
          .toSet()) {
        borrowed.add(owner.borrow());
      }
      final snapshots = <String, MediaAsset>{};
      final sources = <String, MediaBridge>{};
      final selected = <SelectedAsset>[];
      for (final item in items) {
        if (item.kind == PhotoKind.live) {
          if (item._media == null || item._bridge == null) {
            final images =
                item.deliveryFiles.where((f) => f.role == PhotoFileRole.image);
            final videos =
                item.deliveryFiles.where((f) => f.role == PhotoFileRole.video);
            if (images.length != 1 || videos.length != 1) {
              throw PhotoKitException(
                  PhotoKitErrorCode.unsupported, '旧版容器照片包需重新选择并保存为图片和视频后预览。',
                  assetId: item.sourceId);
            }
            snapshots[item.sourceId] = _portableAsset(item.sourceId, item.name,
                images.single.path, videos.single.path,
                imageSha256: images.single.sha256,
                videoSha256: videos.single.sha256,
                imageBytes: images.single.bytes,
                videoBytes: videos.single.bytes);
            sources[item.sourceId] = portable;
          } else {
            snapshots[item.sourceId] = item._media;
            sources[item.sourceId] = item._bridge;
          }
        } else if (item.kind == PhotoKind.video) {
          snapshots[item.sourceId] = MediaAsset.fromMap({
            'assetId': item.sourceId,
            'format': 'video',
            'status': 'verified',
            'displayName': item.name,
            'stillPath': item.previewFile.path,
            'videoPath': item.deliveryFiles.single.path,
            'canPreview': true,
          });
        } else {
          snapshots[item.sourceId] = MediaAsset.fromMap({
            'assetId': item.sourceId,
            'format': 'still',
            'status': 'still',
            'displayName': item.name,
            'stillPath': item.previewFile.path,
          });
        }
        // Do not borrow the album entity. Before FutureBuilder has delivered
        // the snapshot, an entity would trigger a fresh album thumbnail read.
        final source = item._selected;
        // A compressed edit has its own pixels. Only pass the original edit
        // record to the thumbnail if it describes the actual delivered file.
        final copy = source?.displayedCopy;
        final showCopy = copy == null || copy.path == item.previewFile.path;
        selected.add(SelectedAsset(
            id: item.sourceId,
            name: item.name,
            previewPath: item.previewFile.path,
            edit: showCopy ? source?.edit : null,
            staticCopy: showCopy ? source?.staticCopy : null,
            motionEnabled: item.kind != PhotoKind.still));
      }
      await _withBatchResources(items, includeOriginals: false,
          action: () async {
        if (!context.mounted) {
          throw const PhotoKitException(
              PhotoKitErrorCode.sourceUnavailable, '预览页面已关闭。');
        }
        await Navigator.of(context).push<void>(MaterialPageRoute(
            builder: (_) => PhotoPreviewScreen(
                  bridge: _SnapshotPreviewBridge(snapshots, sources),
                  assets: selected,
                  initialIndex: initialIndex,
                )));
      });
    } catch (error) {
      throw _kitError(error);
    } finally {
      portable.close();
      for (final lease in borrowed) {
        await lease.releaseQuietly();
      }
    }
  }

  /// Preview a business-downloaded local pair. Networking remains business-owned.
  /// Keep both source files readable until this Future returns (the route closes).
  /// The cover and thumbnails continue to use the business-owned image; only
  /// the player owns an imported snapshot. No album permission is requested.
  /// Optional hashes/lengths are checked while copying; a mismatch never plays.
  /// Hashes should come from the trusted upload manifest, not the downloaded file.
  static Future<void> openFiles(BuildContext context,
      {required File image,
      required File video,
      String name = '实况照片',
      String? imageSha256,
      String? videoSha256,
      int? imageBytes,
      int? videoBytes}) async {
    if ([imageSha256, videoSha256]
            .whereType<String>()
            .any((hash) => !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(hash)) ||
        [imageBytes, videoBytes].whereType<int>().any((size) => size <= 0)) {
      throw const PhotoKitException(PhotoKitErrorCode.invalidArgument,
          '预期哈希必须为 SHA-256 十六进制字符串，字节数必须为正整数。');
    }
    if (image.absolute.path == video.absolute.path) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '图片与视频不能相同。');
    }
    final portable = PortablePreviewBridge();
    final asset = _portableAsset(
        'local-pair', name, image.absolute.path, video.absolute.path,
        imageSha256: imageSha256,
        videoSha256: videoSha256,
        imageBytes: imageBytes,
        videoBytes: videoBytes);
    try {
      if (!context.mounted) return;
      await Navigator.of(context).push<void>(MaterialPageRoute(
          builder: (_) => PhotoPreviewScreen(
                bridge: _SnapshotPreviewBridge(
                    {asset.assetId: asset}, {asset.assetId: portable}),
                assets: [
                  SelectedAsset(
                      id: asset.assetId,
                      name: name,
                      previewPath: image.absolute.path)
                ],
              )));
    } catch (error) {
      throw _kitError(error);
    } finally {
      portable.close();
    }
  }
}

class _SnapshotPreviewBridge extends MediaBridge {
  _SnapshotPreviewBridge(this.snapshots, this.sources);
  final Map<String, MediaAsset> snapshots;
  final Map<String, MediaBridge> sources;
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      snapshots[id]!;
  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      sources[asset.assetId]!.buildInlinePreview(asset,
          onReady: onReady, onCompleted: onCompleted, onError: onError);
}

MediaAsset _portableAsset(String id, String name, String image, String video,
        {String? imageSha256,
        String? videoSha256,
        int? imageBytes,
        int? videoBytes}) =>
    MediaAsset.fromMap({
      'assetId': id,
      'displayName': name,
      'format': 'portableMotion',
      'status': 'verified',
      'stillPath': image,
      'videoPath': video,
      'canPreview': true,
      'metadata': {
        if (imageSha256 != null) 'expectedStillSha256': imageSha256,
        if (videoSha256 != null) 'expectedVideoSha256': videoSha256,
        if (imageBytes != null) 'expectedStillBytes': imageBytes,
        if (videoBytes != null) 'expectedVideoBytes': videoBytes,
      },
    });
