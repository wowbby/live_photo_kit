import 'package:flutter/material.dart';

import '../media/media_bridge.dart';
import '../media/photo_preparation.dart';
import 'photo_preview_screen.dart';

/// The native camera owns video retakes until the user accepts or exits.
/// Photos and videos from older native adapters still use the editable review.
Future<List<SelectedAsset>?> captureAndReviewPhotos(BuildContext context,
    {required MediaBridge bridge,
    required List<SelectedAsset> initialSelection,
    required int maxSelection,
    required String completionLabel,
    required bool saveToAlbum,
    Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
  final previous = List<SelectedAsset>.of(initialSelection);
  final previousEdits = <String>{
    for (final asset in previous) ...[
      if (asset.edit != null) asset.edit!.path,
      if (asset.staticCopy != null) asset.staticCopy!.path,
    ]
  };
  if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) {
    return null;
  }
  final photo = await bridge.capturePhoto(
      saveToAlbum: saveToAlbum, videoConfirmText: completionLabel);
  if (photo == null) return null;
  final editedPaths = <String>{};
  List<SelectedAsset>? result;
  Future<void>? confirming;
  try {
    if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) {
      return null;
    }
    final navigator = Navigator.of(context);
    final candidates = [...previous, photo];
    final capture = photo.capture!;
    final notices = [...capture.warnings];
    if (capture.isVideo && capture.metadata['videoReviewed'] == true) {
      // The user has already confirmed inside the camera. Preserve the album
      // selection and run the usual preparation without pushing a second page.
      final origin = ModalRoute.of(context);
      String? preparationError;
      try {
        await onConfirm?.call(candidates);
      } catch (error) {
        if (!context.mounted || origin?.isCurrent == false) rethrow;
        // Keep all drafts available for retry if preparing the delivery fails.
        preparationError = error is PhotoPreparationCancelled
            ? '已停止准备，可重新确认。'
            : describeMediaError(error);
      }
      if (preparationError == null) {
        if (!context.mounted || origin?.isActive == false) return null;
        if (notices.isNotEmpty) {
          // The caller's context may be above its Scaffold. Hosts without a
          // registered Scaffold still receive the save error in captureInfo.
          try {
            ScaffoldMessenger.maybeOf(context)
                ?.showSnackBar(SnackBar(content: Text(notices.join('；'))));
          } on FlutterError {
            // A missing notice surface must not discard an accepted video.
          }
        }
        result = candidates;
        return result;
      }
      notices.add(preparationError);
    }
    final route = MaterialPageRoute<List<SelectedAsset>>(
        builder: (previewContext) => PhotoPreviewScreen(
              bridge: bridge,
              assets: candidates,
              recordedVideoId: photo.capture!.isVideo ? photo.id : null,
              initialSelection: candidates,
              initialIndex: candidates.length - 1,
              maxSelection: maxSelection,
              completionLabel: completionLabel,
              showResourceDetails: false,
              initialNotice: notices.isEmpty ? null : notices.join('；'),
              // Keep edits/selection private until Complete succeeds.
              onEdited: !bridge.options.allowEditing
                  ? null
                  : (asset) {
                      for (final path in [
                        asset.edit?.path,
                        asset.staticCopy?.path
                      ]) {
                        if (path != null && !previousEdits.contains(path)) {
                          editedPaths.add(path);
                        }
                      }
                    },
              onComplete: (selection) async {
                final operation = onConfirm?.call(selection);
                confirming = operation;
                try {
                  await operation;
                } finally {
                  confirming = null;
                }
              },
              onConfirmed: (selection) =>
                  Navigator.of(previewContext).pop(List.of(selection)),
            ));
    result = await navigator.push(route);
    // Let the preview release its image readers before removing the draft.
    await route.completed;
    return result;
  } finally {
    // Host navigation may remove review while confirmation is still reading.
    try {
      await confirming;
    } catch (_) {/* Preview reports this error. */}
    if (result == null || !result.any((asset) => asset.id == photo.id)) {
      await bridge.discardCapture(photo.id);
    }
    final keptEdits = <String>{
      for (final asset in result ?? <SelectedAsset>[]) ...[
        if (asset.edit != null) asset.edit!.path,
        if (asset.staticCopy != null) asset.staticCopy!.path,
      ]
    };
    await bridge.discardCaptureReviewEdits(editedPaths.difference(keptEdits));
  }
}
