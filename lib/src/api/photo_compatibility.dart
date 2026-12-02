part of 'photo_picker.dart';

/// An assessment of declared target constraints, not a decoder playback proof.
enum PhotoCompatibilityAction {
  direct,
  remuxRequired,
  transcodeRequired,
  unknown
}

class PhotoCompatibility {
  const PhotoCompatibility(this.action, this.reasons);
  final PhotoCompatibilityAction action;
  final List<String> reasons;
}

class PhotoPlaybackTarget {
  PhotoPlaybackTarget(
      {required Set<String> videoMimeTypes,
      required Set<String> videoCodecs,
      Set<String> imageMimeTypes = const {'image/jpeg', 'image/png'},
      this.maxWidth,
      this.maxHeight,
      this.maxFrameRate,
      this.requiresSdr = false})
      : videoMimeTypes = Set.unmodifiable(videoMimeTypes),
        videoCodecs = Set.unmodifiable(videoCodecs),
        imageMimeTypes = Set.unmodifiable(imageMimeTypes) {
    if (videoMimeTypes.isEmpty ||
        videoCodecs.isEmpty ||
        (maxWidth != null && maxWidth! <= 0) ||
        (maxHeight != null && maxHeight! <= 0) ||
        (maxFrameRate != null &&
            (!maxFrameRate!.isFinite || maxFrameRate! <= 0))) {
      throw ArgumentError('目标播放规格无效');
    }
  }
  final Set<String> videoMimeTypes, videoCodecs, imageMimeTypes;
  final int? maxWidth, maxHeight;
  final double? maxFrameRate;
  final bool requiresSdr;
}

/// Unknown properties stay null. Width/height are encoded dimensions, before rotation.
class PhotoVideoInfo {
  const PhotoVideoInfo(
      {this.mimeType,
      this.codec,
      this.width,
      this.height,
      this.durationMs,
      this.rotationDegrees,
      this.frameRate,
      this.hasAudio,
      this.isHdr});
  final String? mimeType, codec;
  final int? width, height, durationMs, rotationDegrees;
  final double? frameRate;
  final bool? hasAudio, isHdr;

  factory PhotoVideoInfo.fromMetadata(Map<String, Object?> data,
      {String? mimeType}) {
    int? positive(Object? v) =>
        v is num && v.isFinite && v > 0 ? v.toInt() : null;
    final rawCodec = data['videoCodec'] ?? data['codec'];
    final codec = switch (rawCodec) {
      'video/avc' || 'avc1' || 'avc3' || 'h264' => 'h264',
      'video/hevc' || 'hvc1' || 'hev1' || 'hevc' => 'hevc',
      'video/av01' || 'av01' || 'av1' => 'av1',
      _ => rawCodec is String && rawCodec.isNotEmpty ? rawCodec : null
    };
    final fps = data['frameRate'];
    final rotation = data['rotationDegrees'] ?? data['videoOrientation'];
    return PhotoVideoInfo(
        mimeType: mimeType ?? data['mimeType'] as String?,
        codec: codec,
        width: positive(data['videoWidth'] ?? data['width']),
        height: positive(data['videoHeight'] ?? data['height']),
        durationMs: positive(data['videoDurationMs'] ??
            data['durationMs'] ??
            (data['durationUs'] is num
                ? (data['durationUs'] as num) / 1000
                : null)),
        rotationDegrees: rotation is num && rotation.isFinite
            ? rotation.toInt()
            : int.tryParse('$rotation'),
        frameRate:
            fps is num && fps.isFinite && fps > 0 ? fps.toDouble() : null,
        hasAudio: data['hasAudio'] is bool
            ? data['hasAudio'] as bool
            : switch (data['videoHasAudio']) {
                'yes' || 'true' => true,
                'no' || 'false' => false,
                _ => null
              },
        isHdr: data['isHdr'] is bool ? data['isHdr'] as bool : null);
  }

  Map<String, Object?> toMap() => {
        'mimeType': mimeType,
        'codec': codec,
        'width': width,
        'height': height,
        'durationMs': durationMs,
        'rotationDegrees': rotationDegrees,
        'frameRate': frameRate,
        'hasAudio': hasAudio,
        'isHdr': isHdr
      };

  PhotoCompatibility assess(PhotoPlaybackTarget target) {
    final incompatible = <String>[], unknown = <String>[];
    if (codec == null) {
      unknown.add('codec');
    } else if (!target.videoCodecs.contains(codec)) {
      incompatible.add('codec');
    }
    void check(String key, num? value, num? limit) {
      if (limit == null) return;
      if (value == null || !value.isFinite || value <= 0) {
        unknown.add(key);
      } else if (value > limit) {
        incompatible.add(key);
      }
    }

    check('width', width, target.maxWidth);
    check('height', height, target.maxHeight);
    check('frameRate', frameRate, target.maxFrameRate);
    if (target.requiresSdr) {
      if (isHdr == null) {
        unknown.add('isHdr');
      } else if (isHdr!) {
        incompatible.add('isHdr');
      }
    }
    final mimeMismatch =
        mimeType != null && !target.videoMimeTypes.contains(mimeType);
    if (mimeType == null) unknown.add('mimeType');
    final reasons = List<String>.unmodifiable([
      ...incompatible,
      ...unknown,
      if (mimeMismatch) 'mimeType',
    ]);
    if (incompatible.isNotEmpty) {
      return PhotoCompatibility(
          PhotoCompatibilityAction.transcodeRequired, reasons);
    }
    if (unknown.isNotEmpty) {
      return PhotoCompatibility(PhotoCompatibilityAction.unknown, reasons);
    }
    if (mimeMismatch) {
      final iso = const {'video/mp4', 'video/quicktime'};
      return PhotoCompatibility(
          iso.contains(mimeType) && target.videoMimeTypes.any(iso.contains)
              ? PhotoCompatibilityAction.remuxRequired
              : PhotoCompatibilityAction.unknown,
          reasons);
    }
    return const PhotoCompatibility(PhotoCompatibilityAction.direct, []);
  }
}
