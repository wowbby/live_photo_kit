import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'media_asset.dart';
import 'verified_file_copy.dart';

class ExportException implements Exception {
  const ExportException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ExportResult {
  const ExportResult(
      {required this.directory,
      required this.manifestPath,
      required this.bundlePath,
      required this.files,
      required this.originalCount,
      required this.totalBytes});
  final String directory;
  final String manifestPath;
  final String bundlePath;
  final List<String> files;
  final int originalCount;
  final int totalBytes;
}

/// Copies byte-for-byte originals and checks hashes before publishing a manifest.
/// The manifest certifies copying, not camera provenance or device playback.
class ExportService {
  static const _stagingPrefix = '.pending-';

  Future<ExportResult> export(MediaAsset asset, Directory root,
      {void Function(int done, int total)? onProgress}) async {
    if (!asset.canExportOriginals) {
      throw const ExportException('原始资源不完整，无法导出完整照片。请重新读取或选择其他照片。');
    }
    await root.create(recursive: true);
    final stage = await root.createTemp(_stagingPrefix);
    try {
      final entries = <Map<String, Object?>>[];
      var totalBytes = 0;
      for (var i = 0; i < asset.resources.length; i++) {
        final resource = asset.resources[i];
        final source = File(resource.path);
        if (await FileSystemEntity.type(source.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await source.length() != resource.bytes) {
          throw ExportException('资源丢失或大小发生变化：${resource.name}。请重新读取。');
        }
        final relativePath = p.join(
            resource.isOriginal ? 'originals' : 'derived',
            '${(i + 1).toString().padLeft(2, '0')}_${_safeName(resource.name)}');
        final target = File(p.join(stage.path, relativePath));
        await target.parent.create(recursive: true);
        final copied = await copyVerifiedFile(source, target, resource.bytes);
        totalBytes += resource.bytes;
        entries.add({
          'relativePath': relativePath,
          'originalName': resource.name,
          'role': resource.role,
          'mimeType': resource.mimeType,
          'isOriginal': resource.isOriginal,
          'bytes': resource.bytes,
          'sha256': copied.toString(),
        });
        onProgress?.call(i + 1, asset.resources.length);
      }
      // Do not persist transient source paths as part of the portable manifest.
      final manifest = {
        'schemaVersion': 1,
        'complete': true,
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'verification': 'source-and-copy-sha256',
        'asset': {
          'assetId': asset.assetId,
          'platform': asset.platform,
          'format': asset.format,
          'status': asset.status,
          'displayName': asset.displayName,
          'metadata': asset.metadata,
          'warnings': asset.warnings,
        },
        'files': entries,
      };
      await File(p.join(stage.path, 'manifest.json')).writeAsString(
          const JsonEncoder.withIndent('  ').convert(manifest),
          flush: true);
      final bundleInputs = [
        ...entries.map((e) => e['relativePath']! as String),
        'manifest.json',
      ];
      final stagePath = stage.path;
      // ZIP CRC calculation and encoding are synchronous. Keep them off the UI isolate.
      await Isolate.run(() => _writeBundle(stagePath, bundleInputs));
      final finalDirectory = p.join(root.path,
          'photo_${DateTime.now().toUtc().microsecondsSinceEpoch}_${p.basename(stage.path).substring(_stagingPrefix.length)}');
      await stage.rename(finalDirectory);
      final manifestPath = p.join(finalDirectory, 'manifest.json');
      return ExportResult(
          directory: finalDirectory,
          manifestPath: manifestPath,
          bundlePath: p.join(finalDirectory, 'bundle.zip'),
          files: [
            ...entries.map(
                (e) => p.join(finalDirectory, e['relativePath']! as String)),
            manifestPath
          ],
          originalCount: asset.resources.where((r) => r.isOriginal).length,
          totalBytes: totalBytes);
    } catch (error) {
      if (await stage.exists()) await stage.delete(recursive: true);
      if (error is ExportException) rethrow;
      throw ExportException('导出失败，未生成完整导出：$error');
    }
  }

  String _safeName(String name) {
    final normalized = p.posix
        .basename(name.replaceAll('\\', '/'))
        .replaceAll(RegExp(r'[\x00-\x1f\x7f<>:"|?*]'), '_')
        .replaceAll('..', '_')
        .trim();
    if (normalized.isEmpty || normalized == '.') return 'resource';
    return normalized.length <= 120
        ? normalized
        : normalized.substring(normalized.length - 120);
  }
}

Future<void> _writeBundle(String directory, List<String> relativePaths) async {
  final encoder = ZipFileEncoder();
  encoder.create(p.join(directory, 'bundle.zip'), level: ZipFileEncoder.STORE);
  try {
    for (final relativePath in relativePaths) {
      await encoder.addFile(File(p.join(directory, relativePath)), relativePath,
          ZipFileEncoder.STORE);
    }
  } finally {
    await encoder.close();
  }
}
