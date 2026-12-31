import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/photo_picker_options.dart';
import '../media/media_bridge.dart';
import 'album_video_duration.dart';
import 'photo_thumbnail.dart';
import 'photo_wall_album_style.dart';
import 'photo_wall_grid_marks.dart';

const ohosWallChannel = MethodChannel('live_photo_kit/media');
typedef WallPhoto = ({String id, bool moving, int? videoSeconds});
const _pageSize = 60;

Future<List<WallPhoto>> readWallPhotos(String albumId, int offset,
    {PhotoMediaMode mode = PhotoMediaMode.photoOnly}) async {
  final page =
      await ohosWallChannel.invokeListMethod<Object?>('wallAlbumPage', {
    'albumId': albumId,
    'offset': offset,
    'limit': _pageSize,
    if (mode != PhotoMediaMode.photoOnly) 'albumMode': mode.name
  });
  if (page == null) throw StateError('图库未返回照片列表。');
  return [
    for (final item in page.cast<Map>())
      (
        id: item['id'] as String,
        moving: item['moving'] == true,
        videoSeconds: item['video'] == true
            ? ((item['durationMs'] as num? ?? 0) / 1000).round()
            : null
      )
  ];
}

class OhosPhotoWallGrid extends StatefulWidget {
  const OhosPhotoWallGrid({
    super.key,
    required this.albumId,
    this.mode = PhotoMediaMode.photoOnly,
    this.dark = false,
    this.selectedColor = PhotoWallAlbumStyle.accent,
    required this.selectedIds,
    required this.selectionFull,
    required this.assetFor,
    required this.allowLivePhoto,
    required this.onSelect,
    required this.onPreview,
    required this.onAccessError,
  });
  final String albumId;
  final PhotoMediaMode mode;
  final bool dark;
  final Color selectedColor;
  final List<String> selectedIds;
  final bool selectionFull;
  final SelectedAsset Function(String) assetFor;
  final bool allowLivePhoto;
  final ValueChanged<String> onSelect;
  final void Function(String, List<String>) onPreview;
  final ValueChanged<Object> onAccessError;

  @override
  State<OhosPhotoWallGrid> createState() => _OhosPhotoWallGridState();
}

class _OhosPhotoWallGridState extends State<OhosPhotoWallGrid> {
  final _photos = <WallPhoto>[];
  final _seen = <String>{};
  final _scroll = ScrollController();
  bool _loading = false, _more = true;
  int _offset = 0;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_nearEnd);
    _read();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _nearEnd() {
    if (_scroll.hasClients &&
        _scroll.position.extentAfter < 320 &&
        _error == null) {
      _read();
    }
  }

  Future<void> _read() async {
    if (_loading || !_more) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final photos =
          await readWallPhotos(widget.albumId, _offset, mode: widget.mode);
      if (!mounted) return;
      setState(() {
        _offset += photos.length;
        _more = photos.length == _pageSize;
        _photos.addAll(photos.where((p) => _seen.add(p.id)));
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _nearEnd();
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
      widget.onAccessError(error);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_photos.isEmpty && _error == null) {
      return Center(
          child: _loading
              ? const CircularProgressIndicator()
              : Text(
                  switch (widget.mode) {
                    PhotoMediaMode.photoOnly => '相册中暂无照片',
                    PhotoMediaMode.videoOnly => '相册中暂无视频',
                    PhotoMediaMode.photoAndVideo => '相册中暂无照片或视频',
                  },
                  style: TextStyle(
                      color: widget.dark ? Colors.white70 : Colors.black54)));
    }
    return Column(children: [
      if (_error != null)
        TextButton(onPressed: _read, child: const Text('照片加载失败，点击重试')),
      Expanded(child: LayoutBuilder(builder: (context, size) {
        const columns = PhotoWallAlbumStyle.columns;
        const space = PhotoWallAlbumStyle.gridSpacing,
            inset = PhotoWallAlbumStyle.gridInset;
        final edge =
            (size.maxWidth - 2 * inset - (columns - 1) * space) / columns;
        final full = _more ||
            ((_photos.length + columns - 1) ~/ columns) * (edge + space) >
                size.maxHeight;
        // Keep the newest row in view and grow older pages above it.
        return Directionality(
          textDirection: full ? TextDirection.rtl : TextDirection.ltr,
          child: GridView.builder(
            controller: _scroll,
            reverse: full,
            padding: const EdgeInsets.symmetric(horizontal: inset, vertical: 6),
            itemCount: _photos.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                mainAxisSpacing: space,
                crossAxisSpacing: space),
            itemBuilder: (context, index) {
              final photo = _photos[full ? index : _photos.length - index - 1];
              final asset = widget.assetFor(photo.id);
              final selected = widget.selectedIds.contains(photo.id);
              final kind = photo.videoSeconds == null ? '照片' : '视频';
              final pixels = (edge * MediaQuery.devicePixelRatioOf(context))
                  .ceil()
                  .clamp(32, 512);
              final content = Stack(fit: StackFit.expand, children: [
                GestureDetector(
                    onTap: () => widget.onPreview(
                        photo.id, _photos.map((p) => p.id).toList()),
                    child: Semantics(
                        image: true,
                        label: '预览$kind',
                        child: asset.displayedCopy != null
                            ? PhotoThumbnail(selected: asset)
                            : _Thumbnail(
                                key: ValueKey((photo.id, pixels)),
                                id: photo.id,
                                mode: widget.mode,
                                size: pixels,
                                onAccessError: widget.onAccessError))),
                if (photo.videoSeconds != null)
                  AlbumVideoDuration(seconds: photo.videoSeconds!)
                else if (!widget.dark && asset.displaysStatic)
                  PhotoWallStaticMark(edited: asset.edit != null)
                else if (photo.moving &&
                    widget.allowLivePhoto &&
                    !asset.displaysStatic)
                  const PhotoWallLiveMark(),
                Positioned(
                    right: 0,
                    bottom: 0,
                    child: PhotoWallSelectionMark(
                        key: ValueKey('album-select-${photo.id}'),
                        selected: selected,
                        selectedColor: widget.selectedColor,
                        semanticLabel: selected ? '取消选择$kind' : '选择$kind',
                        targetSize: (edge * .65).clamp(0.0, 48.0),
                        onTap: () => widget.onSelect(photo.id))),
              ]);
              return ClipRRect(
                key: ValueKey(photo.id),
                borderRadius:
                    BorderRadius.circular(PhotoWallAlbumStyle.tileRadius),
                child: widget.dark
                    ? content
                    : PhotoWallGridTile(
                        disabled: widget.selectionFull && !selected,
                        child: content,
                      ),
              );
            },
          ),
        );
      })),
    ]);
  }
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail(
      {super.key,
      required this.id,
      required this.size,
      required this.mode,
      required this.onAccessError});
  final String id;
  final int size;
  final PhotoMediaMode mode;
  final ValueChanged<Object> onAccessError;
  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  late final _bytes = _load();
  Future<Uint8List?> _load() async {
    try {
      return await ohosWallChannel
          .invokeMethod<Uint8List>('wallAlbumThumbnail', {
        'id': widget.id,
        'size': widget.size,
        if (widget.mode != PhotoMediaMode.photoOnly)
          'albumMode': widget.mode.name
      });
    } catch (error) {
      if (mounted) widget.onAccessError(error);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
      color: const Color(0xffe9e9ea),
      child: FutureBuilder<Uint8List?>(
          future: _bytes,
          builder: (context, snapshot) {
            if (snapshot.hasData) {
              return Image.memory(snapshot.data!,
                  fit: BoxFit.cover,
                  excludeFromSemantics: true,
                  errorBuilder: (_, __, ___) => const Icon(
                      Icons.broken_image_outlined,
                      color: Colors.black38));
            }
            if (snapshot.connectionState == ConnectionState.done) {
              return const Icon(Icons.broken_image_outlined,
                  color: Colors.black38);
            }
            return const SizedBox.expand();
          }));
}
