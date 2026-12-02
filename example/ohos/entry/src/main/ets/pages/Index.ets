
import common from '@ohos.app.ability.common';
import { FlutterPage } from '@ohos/flutter_ohos'
import { EmbeddedPhotoPickerOverlay } from 'live_photo_kit';

let storage = LocalStorage.getShared()
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS'

@Entry(storage)
@Component
struct Index {
  private context = getContext(this) as common.UIAbilityContext
  @LocalStorageLink('viewId') viewId: string = "";

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      FlutterPage({ viewId: this.viewId })
      EmbeddedPhotoPickerOverlay()
    }.width('100%').height('100%')
  }

  onPageHide(): void {
    AppStorage.setOrCreate('livePhotoPickerPageVisible', false);
  }

  onPageShow(): void {
    AppStorage.setOrCreate('livePhotoPickerPageVisible', true);
  }

  onBackPress(): boolean {
    this.context.eventHub.emit(EVENT_BACK_PRESS)
    return true
  }
}
