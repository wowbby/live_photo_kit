import { MediaCapture, handleMediaCaptureBack } from 'live_photo_kit';

@Entry
@Component
struct MediaCapturePage {
  onBackPress(): boolean { return handleMediaCaptureBack(); }

  build() { Column() { MediaCapture() }.width('100%').height('100%') }
}
