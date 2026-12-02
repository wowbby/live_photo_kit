# live_photo_kit

Flutter package for choosing photos and videos, taking a photo, recording a video and reviewing a selection on iOS, Android and OpenHarmony. Photos can include paired live-photo resources.

## Install

Add a Git dependency to your Flutter project's pubspec and run `flutter pub get`. Use a commit hash for reproducible builds.

```yaml
dependencies:
  live_photo_kit:
    git:
      url: https://github.com/wowbby/live_photo_kit.git
      ref: main
```

## Pick media

```dart
import 'package:live_photo_kit/live_photo_kit.dart';

final result = await PhotoPicker.open(context,
  options: const PhotoPickerOptions(
    maxCount: 3,
    albumMode: PhotoMediaMode.photoOnly,
    allowEditing: false,
  ),
);
try {
  if (result.isCancelled) return;
  for (final item in result.items) {
    for (final file in item.deliveryFiles) {
      // Consume file.path here, or persist a copy before disposing the result.
    }
  }
} finally {
  await result.dispose();
}
```

Use `PhotoPicker.captureAndReview` to open the camera directly, and `PhotoMediaMode.videoOnly` for video. The optional asynchronous `validateSelection` callback receives prepared files before confirmation. Throw a `PhotoKitException` with a user-facing message to let the user revise the selection. File paths handed to that callback are temporary.

On iOS, `PhotoPicker.pickVideoAssetId` selects a single Photos identifier for callers that export media themselves. Its `validate` callback can reject a candidate using Photos metadata before selection. Cancellation returns null. To retain a platform-specific picker and its existing file or URI grants, pass its presentation callback to `PhotoPicker.withPlatformPicker`. The component coordinates it with other picker visits and the provider owns its result.

## Host setup

- Provide a Material app with Flutter localization delegates. The package requires Dart 3.6.2 or later in the Dart 3 series.
- iOS requires version 15 or later. Set the photo-library usage description, plus the camera, microphone and add-to-library descriptions for the corresponding capture and save features.
- Android uses Java 17. Configure host media-read permissions for the Android versions and media types you support. The plugin manifest declares its camera and preview activities and its capture permissions.
- OpenHarmony requires a Flutter OHOS engine. Place `EmbeddedPhotoPickerOverlay` over the active Flutter page and register `pages/MediaCapture` and `pages/MovingPhotoPreview` in your entry profile. Examples of the ArkUI wrappers are under `example/ohos/entry/src/main/ets/pages/`. Declare camera and microphone permissions for the capture modes you expose.

Run `flutter test` for the Dart and widget suite. The native test entry points are `android/run-parser-tests.sh`, `ios/run_native_tests.sh` and `node --test ohos/tests/*.test.cjs`. For OpenHarmony tests, make TypeScript available through Node's module resolution (including via NODE_PATH).
