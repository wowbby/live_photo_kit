import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';

void main() {
  final target = PhotoPlaybackTarget(
      videoMimeTypes: {'video/mp4'},
      videoCodecs: {'h264'},
      maxWidth: 1920,
      maxHeight: 1920,
      maxFrameRate: 30);
  test('unknown metadata never promises direct playback', () {
    expect(const PhotoVideoInfo().assess(target).action,
        PhotoCompatibilityAction.unknown);
  });
  test('unknown codec does not hide a known container mismatch', () {
    final result =
        const PhotoVideoInfo(mimeType: 'video/quicktime').assess(target);
    expect(result.action, PhotoCompatibilityAction.unknown);
    expect(result.reasons,
        containsAll(['codec', 'width', 'height', 'frameRate', 'mimeType']));
  });
  test('compatible measured video needs no conversion', () {
    expect(
        const PhotoVideoInfo(
                mimeType: 'video/mp4',
                codec: 'h264',
                width: 1080,
                height: 1440,
                frameRate: 30)
            .assess(target)
            .action,
        PhotoCompatibilityAction.direct);
  });
  test('MOV with supported codec suggests remux, HEVC suggests transcode', () {
    expect(
        const PhotoVideoInfo(
                mimeType: 'video/quicktime',
                codec: 'h264',
                width: 1080,
                height: 1440,
                frameRate: 30)
            .assess(target)
            .action,
        PhotoCompatibilityAction.remuxRequired);
    expect(
        const PhotoVideoInfo(mimeType: 'video/mp4', codec: 'hevc')
            .assess(target)
            .action,
        PhotoCompatibilityAction.transcodeRequired);
  });
  test('dimension and HDR constraints are evaluated independently', () {
    expect(
        const PhotoVideoInfo(
                mimeType: 'video/mp4',
                codec: 'h264',
                width: 4000,
                height: 3000,
                frameRate: 30)
            .assess(target)
            .action,
        PhotoCompatibilityAction.transcodeRequired);
    final sdr = PhotoPlaybackTarget(
        videoMimeTypes: {'video/mp4'},
        videoCodecs: {'h264'},
        requiresSdr: true);
    expect(
        const PhotoVideoInfo(mimeType: 'video/mp4', codec: 'h264')
            .assess(sdr)
            .action,
        PhotoCompatibilityAction.unknown);
    expect(
        const PhotoVideoInfo(mimeType: 'video/mp4', codec: 'h264', isHdr: true)
            .assess(sdr)
            .action,
        PhotoCompatibilityAction.transcodeRequired);
  });
}
