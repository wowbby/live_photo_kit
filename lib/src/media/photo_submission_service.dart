import 'dart:io';

import 'media_asset.dart';
import 'media_bridge.dart';
import 'photo_edit.dart';
import 'photo_editor_service.dart';
import 'photo_submission.dart';
import 'photo_preparation.dart';

/// Both chat and Moments use the same atomic, original-preserving preparation.
class PhotoSubmissionService {
  // Keep successful automatic copies for a retry if a later photo fails.
  // This service lives for one picker visit; original files are never changed.
  final _automaticCopies = <String, PhotoEditResult>{};
  Future<List<PreparedPhoto>> prepare(
    List<SelectedAsset> assets, {
    required MediaBridge bridge,
    Map<String, MediaAsset>? mediaCache,
    void Function(int)? onProgress,
    void Function()? checkCancelled,
    void Function(SelectedAsset)? onPreparedAsset,
  }) async {
    final cache = mediaCache ?? <String, MediaAsset>{};
    final prepared = <PreparedPhoto>[];
    var preparingIndex = 0;
    try {
      for (var index = 0; index < assets.length; index++) {
        preparingIndex = index + 1;
        onProgress?.call(preparingIndex);
        var selected = assets[index];
        if (selected.edit == null &&
            !selected.motionEnabled &&
            selected.staticCopy == null) {
          selected = selected.withStaticCopy(_automaticCopies[selected.id]);
        }
        var independentCopy = selected.displayedCopy;
        if (independentCopy != null) {
          try {
            await _validateCopy(selected, independentCopy);
          } catch (_) {
            if (selected.edit != null) rethrow;
            // An automatic static copy can be rebuilt from readable originals.
            selected = selected.withStaticCopy(null);
            independentCopy = null;
          }
        }
        MediaAsset media;
        try {
          media = await bridge.preparation
              .waitForRead(bridge.inspectForSubmission(selected.id));
          cache[selected.id] = media;
        } catch (error) {
          if (independentCopy == null) rethrow;
          final cached = cache[selected.id];
          media = MediaAsset.fromMap({
            ...?cached?.toMap(),
            'assetId': selected.id,
            'platform': bridge.platform,
            'status': 'unavailable',
            'displayName': selected.name,
            'canPreview': false,
            'exportReady': false,
            'warnings': [
              ...?cached?.warnings,
              '原片暂不可读取：${describeMediaError(error)}',
            ],
          });
        }
        checkCancelled?.call();
        if (selected.edit == null &&
            !selected.motionEnabled &&
            selected.staticCopy == null) {
          final copy = await PhotoEditorService().render(
              asset: media,
              recipe: PhotoEditRecipe(),
              directory: await bridge.editDirectory());
          selected = selected.withStaticCopy(copy);
          await _validateCopy(selected, copy);
          _automaticCopies[selected.id] = copy;
          onPreparedAsset?.call(selected);
        }
        if (!selected.displaysStatic && !media.canExportOriginals) {
          throw PhotoResourceException(
              selected.id,
              media.status,
              '${selected.name}：${media.statusLabel}。'
              '请打开照片的资源详情重试，或移除这张照片。');
        }
        checkCancelled?.call();
        prepared.add(PreparedPhoto(selected: selected, media: media));
      }
      return prepared;
    } catch (error) {
      checkCancelled?.call();
      if (error is PhotoPreparationCancelled) rethrow;
      throw PhotoPreparationException(
          assets[preparingIndex - 1].id, preparingIndex, error);
    }
  }

  Future<void> _validateCopy(
      SelectedAsset selected, PhotoEditResult copy) async {
    if (copy.sourceAssetId != selected.id ||
        copy.path.isEmpty ||
        copy.bytes <= 0 ||
        copy.width <= 0 ||
        copy.height <= 0) {
      throw StateError('${selected.name}：静态副本信息无效，请重新编辑或恢复原片。');
    }
    final file = File(copy.path);
    if (!await file.exists() || await file.length() != copy.bytes) {
      throw StateError('${selected.name}：静态副本已丢失或发生变化，请重新编辑或恢复原片。');
    }
  }
}

/// Preserve the original failure for the public API while retaining the UI message.
class PhotoPreparationException extends StateError {
  PhotoPreparationException(this.assetId, this.index, this.cause)
      : super('第 $index 张照片准备失败：${describeMediaError(cause)}');
  final String assetId;
  final int index;
  final Object cause;
  @override
  String toString() => '第 $index 张照片准备失败：${describeMediaError(cause)}';
}

class PhotoResourceException extends StateError {
  PhotoResourceException(this.assetId, this.status, super.message);
  final String assetId;
  final String status;
}
