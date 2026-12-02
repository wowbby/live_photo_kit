import { MovingPhotoPreview } from 'live_photo_kit';

@Entry
@Component
struct MovingPhotoPreviewPage {
  @State private pageVisible: boolean = true;

  onPageHide(): void {
    this.pageVisible = false;
  }

  onPageShow(): void {
    this.pageVisible = true;
  }

  build() {
    Column() {
      MovingPhotoPreview({ pageVisible: this.pageVisible })
    }.width('100%').height('100%')
  }
}
