import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:flutter/services.dart';

import '../media/export_service.dart';
import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import 'media_style.dart';

class ResourceScreen extends StatefulWidget {
  const ResourceScreen(
      {super.key,
      required this.selected,
      required this.bridge,
      required this.onInspected});
  final SelectedAsset selected;
  final MediaBridge bridge;
  final ValueChanged<MediaAsset> onInspected;
  @override
  State<ResourceScreen> createState() => _ResourceScreenState();
}

class _ResourceScreenState extends State<ResourceScreen> {
  MediaAsset? _asset;
  ExportResult? _export;
  String? _error;
  String? _notice;
  String? _busy;
  bool _loading = true;
  bool _played = false;

  @override
  void initState() {
    super.initState();
    _inspect();
  }

  Future<void> _inspect({bool refresh = false}) async {
    setState(() {
      _loading = true;
      _asset = null;
      _error = null;
      _notice = null;
      _export = null;
      _played = false;
    });
    try {
      final asset =
          await widget.bridge.inspect(widget.selected.id, refresh: refresh);
      if (!mounted) return;
      setState(() => _asset = asset);
      widget.onInspected(asset);
    } catch (error) {
      if (mounted) setState(() => _error = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _preview() async {
    final asset = _asset;
    if (asset == null ||
        (!asset.canPreview && !asset.canPlayVideo) ||
        _busy != null) {
      return;
    }
    setState(() {
      _busy = asset.isVideo ? '正在打开视频' : '正在打开动态预览';
      _error = null;
      _notice = null;
    });
    try {
      if (asset.canPlayVideo) {
        await widget.bridge.playVideo(asset.videoPath!);
        return;
      }
      final played = await widget.bridge.preview(asset);
      if (mounted) {
        setState(() {
          _played = _played || played;
          _notice = played ? '已收到原生动态播放回调，请同时检查声音和方向。' : '已关闭预览，未收到动态播放回调。';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _exportOriginals() async {
    final asset = _asset;
    if (asset == null || !asset.canExportOriginals || _busy != null) return;
    setState(() {
      _busy = '正在导出并校验原始文件';
      _error = null;
      _notice = null;
    });
    try {
      final directory = await widget.bridge.exportDirectory();
      final result = await widget.bridge.withRetainedResources(
          asset,
          () => ExportService().export(
                asset,
                directory,
                onProgress: (done, total) {
                  if (mounted) setState(() => _busy = '正在校验 $done/$total 个资源');
                },
              ));
      if (mounted) {
        setState(() {
          _export = result;
          _notice = '已导出 ${result.originalCount} 个原始资源，全部通过 SHA-256 复制校验。';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _share() async {
    if (_export == null || _busy != null) return;
    setState(() {
      _busy = '正在打开文件保存或分享';
      _error = null;
    });
    try {
      await widget.bridge.share(_export!);
    } catch (error) {
      if (mounted) setState(() => _error = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) => Theme(
      data: MediaStyle.theme,
      child: PopScope(
        canPop: _busy == null,
        child: Scaffold(
          appBar: AppBar(title: const Text('照片详情'), actions: [
            IconButton(
                tooltip: '重新读取',
                onPressed: _busy != null || _loading
                    ? null
                    : () => _inspect(refresh: true),
                icon: const Icon(Icons.refresh)),
          ]),
          body: _loading
              ? const Center(
                  child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 20),
                        Text('正在读取原始资源'),
                        SizedBox(height: 8),
                        Text('云端照片可能需要下载，请保持联网。',
                            style: TextStyle(color: MediaStyle.muted)),
                      ])))
              : _error != null && _asset == null
                  ? _loadError()
                  : _content(),
        ),
      ));

  Widget _loadError() => Center(
      child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline,
                size: 40, color: MediaStyle.warning),
            const SizedBox(height: 16),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 20),
            FilledButton(
                onPressed: () => _inspect(refresh: true),
                child: const Text('重新读取')),
          ])));

  Widget _content() {
    final asset = _asset;
    if (asset == null) return const SizedBox.shrink();
    return ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        children: [
          GestureDetector(
            onLongPress: asset.canPreview && _busy == null ? _preview : null,
            child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: ColoredBox(
                      color: Colors.black,
                      child: Stack(fit: StackFit.expand, children: [
                        if (asset.stillPath != null)
                          Image.file(File(asset.stillPath!),
                              fit: BoxFit.contain,
                              cacheWidth: 1400,
                              errorBuilder: (_, __, ___) => _coverUnavailable())
                        else
                          _coverUnavailable(),
                        Positioned(
                            bottom: 12,
                            left: 12,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(20)),
                              child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6),
                                  child: Text(
                                      asset.isVideo
                                          ? '视频封面'
                                          : asset.canPreview
                                              ? '静态封面 · 长按动态预览'
                                              : '静态封面',
                                      style: const TextStyle(fontSize: 12))),
                            )),
                      ])),
                )),
          ),
          const SizedBox(height: 18),
          Text(asset.formatLabel,
              style: const TextStyle(
                  color: MediaStyle.ink,
                  fontWeight: FontWeight.w600,
                  fontSize: 20)),
          const SizedBox(height: 6),
          Text(asset.statusLabel,
              style: TextStyle(
                  color: asset.status == 'verified'
                      ? MediaStyle.accent
                      : MediaStyle.muted)),
          const SizedBox(height: 4),
          Text(asset.displayName,
              style: const TextStyle(color: MediaStyle.muted)),
          if (asset.isMotion)
            Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(_played ? '本次已收到动态播放回调' : '动态预览尚未验证；封面仅用于辨认照片。',
                    style: const TextStyle(
                        fontSize: 12, color: MediaStyle.muted))),
          const SizedBox(height: 18),
          Wrap(spacing: 10, runSpacing: 10, children: [
            if (asset.isMotion || asset.isVideo)
              FilledButton.icon(
                  onPressed:
                      (asset.canPreview || asset.canPlayVideo) && _busy == null
                          ? _preview
                          : null,
                  icon: const Icon(Icons.play_circle_outline),
                  label: Text(asset.isVideo ? '播放视频' : '动态预览')),
            OutlinedButton.icon(
                onPressed: asset.canExportOriginals && _busy == null
                    ? _exportOriginals
                    : null,
                icon: const Icon(Icons.file_download_outlined),
                label: Text(asset.isMotion ? '完整导出' : '导出原图')),
          ]),
          if (!asset.canExportOriginals)
            const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Text('原始资源尚未完整确认，当前不能完整导出。',
                    style: TextStyle(color: MediaStyle.warning))),
          if (_busy != null)
            Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Row(children: [
                  const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 10),
                  Expanded(child: Text(_busy!)),
                ])),
          if (_error != null)
            Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(_error!,
                    style: const TextStyle(color: MediaStyle.warning))),
          if (_notice != null)
            Padding(
                padding: const EdgeInsets.only(top: 16), child: Text(_notice!)),
          for (final warning in asset.warnings)
            Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(warning,
                    style: const TextStyle(
                        color: MediaStyle.warning, fontSize: 13))),
          if (_export != null) _exportCard(),
          const SizedBox(height: 24),
          Text('资源明细',
              style: const TextStyle(
                  color: MediaStyle.ink,
                  fontWeight: FontWeight.w600,
                  fontSize: 17)),
          const SizedBox(height: 8),
          for (final resource in asset.resources)
            ListTile(
              tileColor: MediaStyle.surface,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
              leading: Icon(resource.mimeType.startsWith('video/')
                  ? Icons.movie_outlined
                  : Icons.insert_drive_file_outlined),
              title: Text(resource.name,
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w500),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis),
              subtitle: Text(
                  '${resource.isOriginal ? '原始资源' : '派生预览'} · ${resource.role}\n${resource.mimeType} · ${_bytes(resource.bytes)}'),
            ),
          const Divider(),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('识别与配对信息'),
            children: [
              Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(
                      const JsonEncoder.withIndent('  ').convert({
                        'platform': asset.platform,
                        'assetId': asset.assetId,
                        'format': asset.format,
                        'status': asset.status,
                        ...asset.metadata,
                      }),
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 12))),
              const SizedBox(height: 12)
            ],
          ),
        ]);
  }

  Widget _coverUnavailable() => const Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.image_not_supported_outlined,
            color: MediaStyle.muted, size: 44),
        SizedBox(height: 10),
        Text('此格式封面无法显示', style: TextStyle(color: MediaStyle.muted)),
      ]));

  Widget _exportCard() => Card(
      margin: const EdgeInsets.only(top: 18),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('导出已保存 · ${_bytes(_export!.totalBytes)}'),
          const SizedBox(height: 8),
          SelectableText(_export!.directory,
              style: const TextStyle(fontSize: 12, color: MediaStyle.muted)),
          const SizedBox(height: 8),
          const Text('包含原始资源、派生预览（如有）与 manifest.json。文件仍在本机。',
              style: TextStyle(fontSize: 12, color: MediaStyle.muted)),
          Wrap(spacing: 8, children: [
            TextButton.icon(
                onPressed: _busy != null ? null : _share,
                icon: const Icon(Icons.ios_share),
                label: const Text('保存到文件 / 分享')),
            TextButton(
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: _export!.directory)),
                child: const Text('复制路径')),
          ]),
        ]),
      ));

  String _bytes(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB'
      : bytes >= 1024
          ? '${(bytes / 1024).toStringAsFixed(1)} KB'
          : '$bytes B';
}
