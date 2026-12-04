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

## H5 temporary ESS preview uploads

Register `chooseMediaAndUploadToEss` in the host WebView and forward the
decoded arguments to the optional uploader. The host supplies its current
session token and a signed GET to `/api/file/requrl`. Return the decoded ESS
credential response from that GET, after verifying it in the host.

```dart
import 'package:live_photo_kit/ess_preview_upload.dart';

final uploader = EssPreviewUploader(
  getAccessToken: currentSessionToken,
  requestUploadUrl: requestSignedUploadUrl,
  maxConcurrentUploads: 6,
);

final reply = await uploader.handleH5Call(context, arguments,
    embeddedInHostRoute: true); // Set for an album inside a host-owned route.
// Deliver reply once to the document that made this call.
```

`embeddedInHostRoute` defaults to false. On OpenHarmony the host must also
mount the picker overlay described below. A call can select 1–9 media items.
Photos include both stills and live photos. H5 can also set the editing
options for this call and supply per-format estimates when known.

```json
{
  "maxCount": 2,
  "mediaTypes": ["photo", "video"],
  "allowEditing": true,
  "requireCropOnConfirm": false,
  "prefetch": [
    {"mimeType": "image/jpeg", "count": 2},
    {"mimeType": "video/quicktime", "count": 1}
  ]
}
```

`allowEditing` defaults to `true` and controls the photo editing tools.
`requireCropOnConfirm` defaults to `false`. Set it to `true` to open
the crop tool for each unedited still photo at confirmation. The user can
adjust the crop or accept the full frame. Live photos
retain their paired resources and videos skip the crop step. Cancelling the
crop returns to the selection. Both options take JSON booleans. Disabling
editing while requiring a crop returns `invalidArgument` before selection.

Each ticket uses `appType=617`, the media type and its canonical filename
extension. A format estimate counts files. For example, one live photo can
use one image ticket and one video ticket. The uploader requests missing
formats after confirmation, including any format introduced by editing.
Selection count alone can be supplied without prefetch. Only matching tickets
from the same call and login are reused. The app keeps signing parameters
and upload credentials private.

The host can set `maxConcurrentUploads` from 1 through 18. The default is 3.
This limits concurrent files per confirmed selection. Each live photo contributes
two files. Speculative ticket requests during selection have a separate limit of 3.

A successful response contains HTTPS preview links in selection order.
A selection from iOS Photos uses the current album version, including system
crops and video trims. An album Live Photo uses the still and motion resources
from the same current rendition. If Photos cannot supply the pair, selection
reports a preparation error. The picker can copy an unedited local video
directly. Photos renders trimmed videos and compositions.
A live photo occupies one item and requires both uploads. Editing a live
photo in the picker or switching off motion there delivers the confirmed still.

```json
{"status":"success","items":[
  {"kind":"live","imageUrl":"https://preview.example/still","videoUrl":"https://preview.example/motion"},
  {"kind":"video","videoUrl":"https://preview.example/video"}
]}
```

A still item contains `kind: "still"` and `imageUrl`. With `handleH5Call`, the
album or preview stays open after confirmation. A centered overlay shows “正在上传…” while the
files are prepared and uploaded. Multiple selections show completed media
items, counting a live photo after both files succeed. A single video shows
the percentage written and reaches 100% when ESS confirms success. The host
can pass its own spinner through `uploadIndicatorBuilder`.

Cancelling the upload or encountering a file error leaves the selection and
edits available for another confirmation. The original H5 call stays pending.
Leaving the picker returns `{"status":"cancelled","items":[]}`. A failure
that prevents opening the picker returns `status: "error"` and a code.
Callers using the lower-level `chooseMediaAndUploadToEss(pick: ...)` receive
file failures directly, with the zero-based item `index` and file `role`.
Completed PUTs can leave temporary objects in ESS after cancellation or failure.
URL lifetime and playback compatibility depend on the service and target WebView.

Each confirmed file shares one retry across credential requests, connection
setup, and ticket expiration. Each file waits a random 200–400 ms before
retrying. The host can throw `const EssPreviewTicketRequestTransient()` for a
temporary credential service failure. Credential timeouts and socket failures
also qualify. A PUT connection failure before sending the body reuses its
ticket. The storage service decides expiration even if the device clock is
ahead. An explicit expiration response allows the uploader to replace the ticket.

File reads and writes each have a three-minute inactivity limit. A progressing
video upload can take longer than three minutes. After sending the body, the
client waits up to three minutes for the response headers. A dropped transfer,
an unexpected PUT HTTP status (including 203 or 5xx), or an invalid callback ends
the file's upload with an error. Successfully uploaded files keep their results
during a sibling file's retry.

## Host setup

- Provide a Material app with Flutter localization delegates. The package requires Dart 3.6.2 or later in the Dart 3 series.
- iOS requires version 15 or later. Set the photo-library usage description, plus the camera, microphone and add-to-library descriptions for the corresponding capture and save features.
- Android uses Java 17. Configure host media-read permissions for the Android versions and media types you support. The plugin manifest declares its camera and preview activities and its capture permissions.
- OpenHarmony requires a Flutter OHOS engine. Place `EmbeddedPhotoPickerOverlay` over the active Flutter page and register `pages/MediaCapture` and `pages/MovingPhotoPreview` in your entry profile. Examples of the ArkUI wrappers are under `example/ohos/entry/src/main/ets/pages/`. Declare camera and microphone permissions for the capture modes you expose.

Run `flutter test` for the Dart and widget suite. The native test entry points are `android/run-parser-tests.sh`, `ios/run_native_tests.sh` and `node --test ohos/tests/*.test.cjs`. For OpenHarmony tests, make TypeScript available through Node's module resolution (including via NODE_PATH).
