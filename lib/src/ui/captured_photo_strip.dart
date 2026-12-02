import 'package:flutter/material.dart';

import '../media/media_bridge.dart';
import '../api/photo_picker_options.dart';
import 'photo_thumbnail.dart';
import 'media_style.dart';

/// Local captures stay outside the system album until saving is requested.
class CapturedPhotoStrip extends StatelessWidget {
  static const double _thumbnailSize = 72;
  static const double stripHeight = _thumbnailSize + 16;

  const CapturedPhotoStrip(
      {super.key,
      this.showCamera = true,
      this.captureMode = PhotoMediaMode.photoOnly,
      required this.captures,
      required this.selectedIds,
      required this.canCapture,
      required this.onCapture,
      required this.onPreview,
      required this.onToggle});
  final List<SelectedAsset> captures;
  final Set<String> selectedIds;
  final bool canCapture;
  final bool showCamera;
  final PhotoMediaMode captureMode;
  final VoidCallback onCapture;
  final ValueChanged<SelectedAsset> onPreview, onToggle;

  Widget _cameraButton() => TextButton.icon(
        key: const Key('album-camera'),
        onPressed: canCapture ? onCapture : null,
        style: TextButton.styleFrom(
          foregroundColor: MediaStyle.ink,
          disabledForegroundColor: MediaStyle.muted.withValues(alpha: .55),
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
        ),
        icon: Icon(
            captureMode == PhotoMediaMode.videoOnly
                ? Icons.videocam_outlined
                : Icons.camera_alt_outlined,
            size: 22),
        label: Text(switch (captureMode) {
          PhotoMediaMode.photoOnly => '拍照',
          PhotoMediaMode.videoOnly => '录像',
          PhotoMediaMode.photoAndVideo => '拍摄',
        }),
      );

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: const BoxDecoration(
          color: MediaStyle.surface,
          border: Border(
            top: BorderSide(color: MediaStyle.line, width: .5),
            bottom: BorderSide(color: MediaStyle.line, width: .5),
          ),
        ),
        child: captures.isEmpty
            ? Align(
                alignment: AlignmentDirectional.centerStart,
                child: _cameraButton())
            : SizedBox(
                height: stripHeight,
                child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    children: [
                      if (showCamera) _cameraButton(),
                      for (final photo in captures)
                        Padding(
                            padding: const EdgeInsetsDirectional.only(start: 8),
                            child: SizedBox.square(
                                dimension: _thumbnailSize,
                                child: ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child:
                                        Stack(fit: StackFit.expand, children: [
                                      Semantics(
                                          label: photo.isKnownVideo
                                              ? '预览录制视频'
                                              : '预览拍摄照片',
                                          button: true,
                                          child: GestureDetector(
                                              onTap: () => onPreview(photo),
                                              child: PhotoThumbnail(
                                                  selected: photo))),
                                      PositionedDirectional(
                                          top: 0,
                                          end: 0,
                                          child: MediaSelectionCorner(
                                              key: ValueKey(
                                                  'capture-select-${photo.id}'),
                                              label:
                                                  '${selectedIds.contains(photo.id) ? '取消选择' : '选择'}${photo.isKnownVideo ? '录制视频' : '拍摄照片'}',
                                              order: selectedIds
                                                      .contains(photo.id)
                                                  ? selectedIds
                                                          .toList()
                                                          .indexOf(photo.id) +
                                                      1
                                                  : null,
                                              onTap: () => onToggle(photo))),
                                    ])))),
                    ])),
      );
}
