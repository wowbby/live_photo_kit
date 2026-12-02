import common from '@ohos.app.ability.common';
import fileUri from '@ohos.file.fileuri';
import window from '@ohos.window';
import { MediaIconButton } from './MediaIconButton';
import { PreviewSession } from '../media/PreviewSession';

@Component
export struct MovingPhotoPreview {
  // onPageShow/onPageHide belong to the host's @Entry, not this component.
  @Prop @Watch('pageVisibilityChanged') pageVisible: boolean = true;
  private abilityVisible: boolean = true;
  private context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
  private controller: VideoController = new VideoController();
  private resumeOnForeground: boolean = false;
  private completedOnce: boolean = false;
  private hostWindow?: window.Window;
  private mounted: boolean = false;
  @State private contentInsets: Padding = {};
  @State private playing: boolean = false;
  @State private muted: boolean = false;
  @State private message: string = '正在准备动态视频…';
  @State private failed: boolean = false;
  private backgroundListener: () => void = () => {
    this.abilityVisible = false;
    this.pauseForVisibility();
  };
  private foregroundListener: () => void = () => {
    this.abilityVisible = true;
    this.resumeForVisibility();
  };

  private pauseForVisibility(): void {
    // Page and ability callbacks can both fire; do not erase the first resume decision.
    if (this.playing) {
      this.resumeOnForeground = true;
      this.controller.pause();
    }
  }
  private resumeForVisibility(): void {
    if (!this.pageVisible || !this.abilityVisible) return;
    if (this.resumeOnForeground && !this.failed && !(PreviewSession.playOnce && this.completedOnce)) {
      this.controller.start();
    }
    this.resumeOnForeground = false;
  }

  private updateInsets = (): void => {
    const host = this.hostWindow;
    if (!host || !host.getWindowProperties().isLayoutFullScreen) {
      this.contentInsets = {};
      return;
    }
    const system = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const navigation = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    this.contentInsets = {
      top: px2vp(system.topRect.height),
      bottom: px2vp(Math.max(system.bottomRect.height, navigation.bottomRect.height)),
      left: px2vp(system.leftRect.width), right: px2vp(system.rightRect.width)
    };
  };

  aboutToAppear(): void {
    this.mounted = true;
    window.getLastWindow(this.context).then((host: window.Window) => {
      if (!this.mounted) return;
      this.hostWindow = host;
      host.on('avoidAreaChange', this.updateInsets);
      this.updateInsets();
    }).catch(() => {});
    this.context.eventHub.on('livePhotoBackground', this.backgroundListener);
    this.context.eventHub.on('livePhotoForeground', this.foregroundListener);
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.hostWindow?.off('avoidAreaChange', this.updateInsets);
    this.controller.stop();
    this.context.eventHub.off('livePhotoBackground', this.backgroundListener);
    this.context.eventHub.off('livePhotoForeground', this.foregroundListener);
    PreviewSession.finish();
  }

  private pageVisibilityChanged(): void {
    if (this.pageVisible) this.resumeForVisibility();
    else this.pauseForVisibility();
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        MediaIconButton({ icon: $r('sys.symbol.chevron_left'), label: '返回', surface: '#111516',
          action: () => this.getUIContext().getRouter().back() })
        Text(PreviewSession.stillPath ? '实况动态预览' : '视频预览')
          .fontSize(18).fontWeight(FontWeight.Medium).fontColor('#F5F8F7')
          .layoutWeight(1).textAlign(TextAlign.Center)
        MediaIconButton({ icon: this.muted ? $r('sys.symbol.speaker_slash') : $r('sys.symbol.speaker_wave_2'),
          label: this.muted ? '开启声音' : '关闭声音', surface: '#111516',
          action: () => { this.muted = !this.muted; } })
      }.width('100%').padding({ left: 8, right: 8, top: 6, bottom: 6 })
      Video({
        src: fileUri.getUriFromPath(PreviewSession.videoPath),
        previewUri: PreviewSession.stillPath ? fileUri.getUriFromPath(PreviewSession.stillPath) : undefined,
        controller: this.controller
      })
        .layoutWeight(1)
        .width('100%')
        .objectFit(ImageFit.Contain)
        .autoPlay(this.pageVisible)
        .controls(!PreviewSession.stillPath)
        .muted(this.muted)
        // Existing manual previews also stop after one pass.
        .loop(false)
        .onStart(() => {
          this.playing = true;
          if (!this.pageVisible || !this.abilityVisible) {
            this.pauseForVisibility();
            return;
          }
          this.completedOnce = false;
          this.message = '正在播放';
        })
        .onUpdate((progress) => {
          if (this.playing && progress.time > 0) PreviewSession.played = true;
        })
        .onPause(() => {
          this.playing = false;
          if (!this.failed) this.message = '已暂停';
        })
        .onFinish(() => {
          this.playing = false;
          this.completedOnce = true;
          if (PreviewSession.playOnce) this.resumeOnForeground = false;
          this.message = '播放结束';
        })
        .onError(() => {
          this.failed = true;
          this.playing = false;
          this.message = '视频播放失败，请返回后重试。';
          PreviewSession.error = this.message;
        });
      if (PreviewSession.stillPath || this.failed) {
        Row({ space: 10 }) {
          Text(this.message).fontColor(this.failed ? '#FFB4AB' : '#B5C1BF')
            .fontSize(14).layoutWeight(1)
          if (PreviewSession.stillPath && !this.failed) {
            MediaIconButton({
              icon: this.playing ? $r('sys.symbol.pause') : $r('sys.symbol.play_fill'),
              label: this.playing ? '暂停' : '播放',
              action: () => { if (this.playing) this.controller.pause(); else this.controller.start(); }
            })
            MediaIconButton({
              icon: $r('sys.symbol.arrow_counterclockwise'), label: '重新播放',
              action: () => { this.controller.setCurrentTime(0, SeekMode.Accurate); this.controller.start(); }
            })
          }
        }.width('100%').padding({ left: 20, right: 16, top: 12, bottom: 12 })
      }
    }.width('100%').height('100%').padding(this.contentInsets).backgroundColor('#111516');
  }
}
