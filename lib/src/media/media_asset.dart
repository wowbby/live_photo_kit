/// Native resource descriptions deliberately keep originals and derivatives apart.
class MediaResource {
  const MediaResource(
      {required this.path,
      required this.name,
      required this.role,
      required this.mimeType,
      required this.bytes,
      required this.isOriginal});

  factory MediaResource.fromMap(Map<Object?, Object?> map) => MediaResource(
        path: map['path'] as String? ?? '',
        name: map['name'] as String? ?? 'resource',
        role: map['role'] as String? ?? 'unknown',
        mimeType: map['mimeType'] as String? ?? 'application/octet-stream',
        bytes: (map['bytes'] as num?)?.toInt() ?? 0,
        isOriginal: map['isOriginal'] == true,
      );

  final String path;
  final String name;
  final String role;
  final String mimeType;
  final int bytes;
  final bool isOriginal;

  Map<String, Object?> toMap() => {
        'path': path,
        'name': name,
        'role': role,
        'mimeType': mimeType,
        'bytes': bytes,
        'isOriginal': isOriginal,
      };
}

class MediaAsset {
  MediaAsset.fromMap(Map<Object?, Object?> map)
      : assetId = map['assetId'] as String? ?? '',
        platform = map['platform'] as String? ?? 'unknown',
        format = map['format'] as String? ?? 'unsupported',
        status = map['status'] as String? ?? 'unsupported',
        displayName = map['displayName'] as String? ?? '未命名照片',
        stillPath = map['stillPath'] as String?,
        videoPath = map['videoPath'] as String?,
        nativeCanPreview = map['canPreview'] == true,
        nativeExportReady = map['exportReady'] == true,
        resources = List.unmodifiable(((map['resources'] as List?) ?? []).map(
            (e) =>
                MediaResource.fromMap(Map<Object?, Object?>.from(e as Map)))),
        metadata = Map<String, Object?>.from(map['metadata'] as Map? ?? {}),
        warnings = List<String>.from(map['warnings'] as List? ?? []);

  final String assetId;
  final String platform;
  final String format;
  final String status;
  final String displayName;
  final String? stillPath;
  final String? videoPath;
  final bool nativeCanPreview;
  final bool nativeExportReady;
  final List<MediaResource> resources;
  final Map<String, Object?> metadata;
  final List<String> warnings;

  bool get isVideo => format == 'video';

  bool get canPlayVideo =>
      isVideo &&
      nativeCanPreview &&
      status == 'verified' &&
      (videoPath?.isNotEmpty ?? false);

  bool get isMotion => const {
        'livePhoto',
        'motionPhoto',
        'movingPhoto',
        'portableMotion'
      }.contains(format);

  bool get canPreview =>
      isMotion &&
      status == 'verified' &&
      nativeCanPreview &&
      (videoPath?.isNotEmpty ?? false);

  /// A bridge flag cannot turn a lone image or derived video into a full pair.
  bool get canExportOriginals {
    if (!nativeExportReady ||
        resources.isEmpty ||
        resources.any((r) => r.bytes <= 0 || r.path.isEmpty)) {
      return false;
    }
    final originals = resources.where((r) => r.isOriginal).toList();
    if (originals.isEmpty) return false;
    if (isVideo) {
      return status == 'verified' &&
          stillPath != videoPath &&
          resources
                  .where((r) =>
                      r.path == stillPath && r.mimeType.startsWith('image/'))
                  .length ==
              1 &&
          originals
                  .where((r) =>
                      r.path == videoPath && r.mimeType.startsWith('video/'))
                  .length ==
              1;
    }
    if (format == 'still' && status == 'still') {
      return originals.any((r) => r.mimeType.startsWith('image/'));
    }
    if (!isMotion || status != 'verified' || (videoPath?.isEmpty ?? true)) {
      return false;
    }
    if (format == 'motionPhoto') {
      return originals.any((r) => r.role == 'originalContainer');
    }
    return originals.any((r) => r.mimeType.startsWith('image/')) &&
        originals.any((r) => r.mimeType.startsWith('video/'));
  }

  String get formatLabel => switch (format) {
        'livePhoto' => 'iOS Live Photo',
        'motionPhoto' => 'Android Motion Photo',
        'movingPhoto' => '鸿蒙动态照片',
        'still' => '普通照片',
        'video' => '视频',
        _ => '未支持的格式',
      };

  String get statusLabel => switch (status) {
        'verified' => isVideo ? '视频已确认' : '动态资源已确认',
        'still' => '静态照片',
        'incomplete' => '动态资源不完整',
        _ => '暂无法验证',
      };

  Map<String, Object?> toMap() => {
        'assetId': assetId,
        'platform': platform,
        'format': format,
        'status': status,
        'displayName': displayName,
        'stillPath': stillPath,
        'videoPath': videoPath,
        'canPreview': nativeCanPreview,
        'exportReady': nativeExportReady,
        'resources': resources.map((r) => r.toMap()).toList(),
        'metadata': metadata,
        'warnings': warnings,
      };
}
