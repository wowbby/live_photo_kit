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

## Local camera and gallery

`PhotoPicker.openCamera` opts into the local camera. A tap takes a photo in
photo or mixed mode. Hold to record in mixed or video mode, then release for
playback. Pinch the viewfinder to zoom. Videos offer retake and confirmation.
Photos open a confirmation screen with optional editing.

```dart
const editor = PhotoEditorOptions(
  tools: [
    PhotoEditorTool.crop, PhotoEditorTool.rotate, PhotoEditorTool.mirror,
    PhotoEditorTool.undo, PhotoEditorTool.redo,
  ],
  cropRatios: [PhotoCropRatio.portrait, PhotoCropRatio.landscape],
  defaultCropRatio: PhotoCropRatio.portrait,
);
const output = PhotoOutputOptions(
  enableImageCompression: true, maxImageBytes: 2 * 1024 * 1024,
  enableVideoCompression: true, maxVideoBytes: 20 * 1024 * 1024,
);

final result = await PhotoPicker.openCamera(context,
  captureMode: PhotoMediaMode.photoAndVideo,
  allowEditing: true, editorOptions: editor,
  saveToAlbum: true, outputOptions: output,
  minRecordingDuration: const Duration(seconds: 1),
  maxRecordingDuration: const Duration(seconds: 15),
);
try {
  if (result.isCancelled) return;
  final file = result.items.single.deliveryFiles.single;
  // Read file.path here. Check captureInfo for the optional album write.
} finally {
  await result.dispose();
}
```

The defaults are photos only, zero minimum and 60 seconds maximum for
recording, editing off, saving off, both compression switches off and no size
limit. The example above explicitly enables these features. Configure the
initial crop mode, locked aspect ratio, icons, colors and labels through
`PhotoEditorOptions`. History controls appear in the header. Image tools
appear in the lower toolbar in the supplied order.

A retake or cancellation discards the draft. Only the final, validated file
is offered to the system album after confirmation. A failed album write keeps
the local result available and reports `captureInfo.saveError`. A review
retains output limits and does not repeat the album write.

Use the same output policy with local album selection.

```dart
final selection = await PhotoPicker.open(context,
  options: const PhotoPickerOptions(
    albumMode: PhotoMediaMode.photoAndVideo, usePhotoWallGrid: true,
    confirmText: '使用', allowEditing: true, editorOptions: editor,
    outputOptions: output,
  ),
);
// Consume selection.items, then await selection.dispose().
```

- `usePhotoWallGrid` reuses three columns, a motion badge at the top left,
  a video duration at the bottom left and a check at the bottom right. It
  keeps the regular confirmation action. With limited library access,
  HarmonyOS controls the column count and selection indicator.
- Existing `PhotoPickerOptions.maxVideoBytes` and `maxVideoDuration` filter
  album sources. Use `outputOptions` to limit final file sizes after processing.
  `maxRecordingBytes` overrides the video limit for new recordings.
- Oversize files block confirmation even after processing. The original is
  retained if compression would increase size and no resizing was requested.
  Intact Live Photos keep both resources and bypass standalone-file policies.
- All operations here are local. Existing capture, photo-wall, H5 and ESS
  callers retain their original defaults.

## H5 temporary ESS preview uploads

Register `baseChooseMediaAndUploadToEss` in the host WebView and forward the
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
H5 controls how a selected live photo is delivered and can configure the editing
tools for each call.

```json
{
  "maxCount": 2,
  "appType": "617",
  "mediaTypes": ["photo", "video"],
  "allowLivePhoto": true,
  "allowEditing": true,
  "requireCropOnConfirm": false,
  "maxUploadSizeMB": 50,
  "defaultCropRatio": "4x3"
}
```

Optional H5 settings for a single visit:

| Option | Values and behavior |
| --- | --- |
| `appType` | Optional ESS application type for this call. Omit it or pass `null` to use `"617"`. Pass a nonempty string or a nonnegative whole JSON number. ESS receives a string. |
| `maxUploadSizeMB` | Positive finite JSON number, including fractions. One MB is 1,048,576 bytes. The limit applies to the sum of the final delivery files, including both parts of each retained live photo. Equality is allowed. Omit for unlimited upload size. An oversized selection stays open for revision before requesting ESS credentials. |
| `defaultCropRatio` | One of `original`, `1x1`, `4x3`, `3x4`, `16x9`. A new photo-wall edit starts at this ratio, defaulting to 3:4. Reopening an edit restores its saved framing. Tap the 3:4 or 4:3 label or its icon to switch ratios. Drag inside the crop to move it, or drag an edge or corner to resize proportionally. The rightmost button undoes one edit and is disabled when the history is empty. |
| `allowDoodle`, `allowText` | Independent JSON booleans, both default to `false`. Enable the drawing or text button for this visit. Editing must be enabled for the buttons to appear. |

Flutter callers can enable the same tools with `PhotoPickerOptions(allowDoodle: true, allowText: true)`. Use `PhotoCropRatio` for `PhotoPickerOptions.defaultCropRatio`.

For H5, `allowLivePhoto` defaults to `false`. A selected live photo then
uploads one image and returns `kind: "still"`. Set it to `true` to allow a
paired image and motion video in one `kind: "live"` item. Standalone videos
are controlled by `mediaTypes`. Pass a JSON boolean for `allowLivePhoto`.

`allowEditing` defaults to `true` and controls the photo editing tools.
With `allowLivePhoto: true`, users can turn motion off or back on in the
selection preview even when editing is disabled.
`requireCropOnConfirm` defaults to `false`. Set it to `true` to open
the crop tool for each unedited still photo at confirmation. The user can
adjust the crop or accept the full frame. Live photos delivered as pairs
and standalone videos skip the crop step. Cancelling the
crop returns to the selection. Both options take JSON booleans. Disabling
editing while requiring a crop returns `invalidArgument` before selection.

After confirmation, the ESS uploader prepares a JPEG (`.jpg`) for each still or
live cover and an H.264 MP4 (`.mp4`, AAC when audio is present) for each video.
Compatible files can be reused. Other source formats are converted locally.
Both parts of a live photo keep the same item index. The batch size limit applies
to these prepared files, before any ESS credential request. Each request,
including a retry, uses the call's `appType` and the extension of the prepared
file. Local picker exports keep their original formats.

The host can set `maxConcurrentUploads` from 1 through 18. The default is 3.
This limits concurrent files per confirmed selection. A live photo delivered
as a pair contributes two files.

A successful response contains HTTPS preview links and ESS object IDs in selection order.
Each ID comes from the credential for the file that finished uploading.
A selection from iOS Photos uses the current album version, including system
crops and video trims. When H5 enables live photos, the pair uses the still and motion resources
from the same current rendition. If Photos cannot supply the pair, selection
reports a preparation error. The picker can copy an unedited local video
directly. Photos renders trimmed videos and compositions.
A paired live photo occupies one item and requires both uploads. Editing a live
photo in the picker or switching off motion there delivers the confirmed still.

```json
{"status":"success","items":[
  {"kind":"live","imageUrl":"https://preview.example/still","imageObjectId":"image-1","videoUrl":"https://preview.example/motion","videoObjectId":"video-2"},
  {"kind":"video","videoUrl":"https://preview.example/video","videoObjectId":"video-3"}
]}
```

A still item contains `kind: "still"`, `imageUrl`, and `imageObjectId`. In the photo-wall image
picker, “完成” returns from preview to the album with the current selection. Tapping “上传”
in the album starts the upload. The photo wall shows “正在上传” with the number
of photos confirmed by ESS out of the selection total. Each photo occupies
one equal step. While files transfer in parallel, the most advanced pending
photo fills the next step according to bytes written. A live photo combines
its still and motion bytes and counts once after both files succeed.
Retries never count the same bytes twice. Video and mixed pickers still use
the host spinner supplied via `uploadIndicatorBuilder`. A single video shows
the percentage written and reaches 100% when ESS confirms success.

After upload retries are exhausted, the picker shows a centered
“上传失败，请重试” toast. Hosts can pass `showUploadFailureToast` to
`handleH5Call` to show their own toast above a native album.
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
