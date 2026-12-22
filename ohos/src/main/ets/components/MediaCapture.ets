import common from '@ohos.app.ability.common';
import display from '@ohos.display';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';
import { MediaIconButton } from './MediaIconButton';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import { CaptureRoute, CaptureRequest } from '../media/CaptureRoute';
import { RecordingCamera } from '../media/RecordingCamera';
import { MEDIA_ACCENT } from '../media/MediaColors';

@Component
export struct MediaCapture {
  private context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
  private surface: XComponentController = new XComponentController();
  private request?: CaptureRequest = CaptureRoute.active;
  private camera?: RecordingCamera;
  private work: Promise<void> = Promise.resolve();
  private dismissed: boolean = false;
  private result: string = '';
  private error?: Error;
  private down: boolean = false;
  private hold: number = -1;
  private timer: number = -1;
  private deadline: number = -1;
  private noticeTimeout: number = -1;
  private started: number = 0;
  private pinchStart: number = 1;
  @State private closeTop: number = 36;
  @State private closeLeft: number = 12;
  @State private footerHeight: number = 112;
  @State private previewHeight: number = 0;
  @State private previewFit: ImageFit = ImageFit.Contain;
  private held: boolean = false;
  private needsMicrophone: boolean = false;
  @State private recordHint: string = '';
  @State private phase: string = 'preparing';
  @State private elapsed: number = 0;
  @State private stops: number[] = [];
  @State private zoom: number = 1;
  @State private canLight: boolean = false;
  @State private light: boolean = false;
  @State private canFlip: boolean = false;
  @State private foreground: boolean = true;
  @State private replayError: boolean = false;
  private retakeAfterStop: boolean = false;
  private backgroundChanged: () => void = () => {
    this.foreground = false;
    if (this.phase !== 'review') this.close();
  };
  private foregroundChanged: () => void = () => { this.foreground = true; };
  private back(): boolean {
    if (this.dismissed) return false;
    if (this.phase === 'review') { this.retake(); return true; }
    if (this.phase === 'stopping' && this.request?.reviewVideo) {
      this.retakeAfterStop = true;
      return true;
    }
    return false;
  }
  private displayChanged: () => void = () => {
    if (!this.dismissed) this.camera?.resizePreview();
  };

  aboutToAppear(): void {
    if (this.request) {
      this.request.cancel = () => this.close();
      this.request.onBack = () => this.back();
      if (this.request.cancelled) {
        this.close();
        return;
      }
      this.camera = new RecordingCamera(this.context, this.surface, this.request,
        () => this.stop(), (error: Error) => this.close('', error));
    }
    display.on('change', this.displayChanged);
    this.context.eventHub.on('livePhotoBackground', this.backgroundChanged);
    this.context.eventHub.on('livePhotoForeground', this.foregroundChanged);
  }

  aboutToDisappear(): void {
    this.dismissed = true;
    this.clearTimers();
    display.off('change', this.displayChanged);
    this.context.eventHub.off('livePhotoBackground', this.backgroundChanged);
    this.context.eventHub.off('livePhotoForeground', this.foregroundChanged);
    this.work.finally(async () => {
      await this.camera?.release();
      if (this.error) this.request?.failed?.(this.error);
      else this.request?.completed?.(this.result);
    });
  }

  private clearTimers(): void {
    clearTimeout(this.hold);
    clearTimeout(this.deadline);
    clearTimeout(this.noticeTimeout);
    clearInterval(this.timer);
  }

  private setNotice(text: string): void {
    clearTimeout(this.noticeTimeout);
    this.recordHint = text;
    if (text && this.request?.cameraSession) {
      this.noticeTimeout = setTimeout(() => { this.recordHint = ''; }, 2500);
    }
  }

  private close(type: string = '', error?: Error): void {
    if (this.dismissed) return;
    this.dismissed = true;
    this.result = type;
    this.error = error;
    this.clearTimers();
    if (this.request?.cameraSession) this.request.dismissDialog?.();
    else this.getUIContext().getRouter().back();
  }

  private run(work: () => Promise<void>): void {
    this.work = this.work.then(async () => {
      if (!this.dismissed) await work();
    }).catch((error: Error) => this.close('', error));
  }

  private initialize(): void {
    if (!this.request) { this.close(); return; }
    this.run(async () => {
      this.needsMicrophone = this.request?.mode === 'photoAndVideo' &&
        abilityAccessCtrl.createAtManager().checkAccessTokenSync(this.context.applicationInfo.accessTokenId, 'ohos.permission.MICROPHONE') !== 0;
      await this.camera?.configure(this.request?.mode === 'photoOnly' || this.needsMicrophone);
      this.refreshControls();
      this.phase = 'ready';
    });
  }

  private record(): void {
    if (this.phase !== 'ready') return;
    if (this.needsMicrophone) {
      this.phase = 'permission';
      this.run(async () => {
        let granted = false;
        try {
          const result = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.context, ['ohos.permission.MICROPHONE']);
          granted = result.authResults.length === 1 && result.authResults[0] === 0;
        } catch (_) { /* Still capture remains available. */ }
        if (this.dismissed) return;
        if (granted) {
          await this.camera?.release();
          await this.camera?.configure();
          this.needsMicrophone = false;
          this.refreshControls();
        }
        this.held = false;
        this.down = false;
        this.recordHint = granted ? '长按开始录像' : '麦克风权限未开启，仍可轻点拍照';
        this.phase = 'ready';
      });
      return;
    }
    this.setNotice('');
    this.phase = 'starting';
    this.run(async () => {
      await this.camera?.start();
      if (this.dismissed) return;
      this.started = Date.now();
      this.elapsed = 0;
      this.phase = 'recording';
      // Reserve a frame interval for the sample already in flight; the exported
      // container duration is checked once the encoder has flushed.
      this.deadline = setTimeout(() => this.stop(), Math.max(1, (this.request?.limitMs || 60000) - 80));
      this.timer = setInterval(() => { this.elapsed = Date.now() - this.started; }, 75);
      if (this.held && !this.down) this.stop();
    });
  }

  private stop(): void {
    if (this.phase !== 'recording') return;
    this.phase = 'stopping';
    this.clearTimers();
    this.run(async () => {
      await this.camera?.stop();
      const minimum = this.request?.minimumMs || 0;
      if (this.request && (minimum || this.request.cameraSession) && !(await this.camera?.meetsMinimum(minimum))) {
        await this.camera?.release();
        if (this.dismissed) return;
        this.phase = 'review';
        this.retake(minimum ? `录像至少需要${minimum / 1000}秒，请重新录制` : '录像时间过短，请重新录制');
        return;
      }
      if (!this.request?.reviewVideo) { this.close('video'); return; }
      if (this.dismissed) return;
      this.phase = 'review';
      this.replayError = false;
      await this.camera?.release();
      if (this.retakeAfterStop && !this.dismissed) this.retake();
    });
  }

  private retake(notice: string = ''): void {
    if (this.dismissed || this.phase !== 'review' || !this.request) return;
    const path = this.request.videoPath;
    this.phase = 'preparing';
    this.retakeAfterStop = false;
    this.down = false;
    this.held = false;
    this.run(async () => {
      // Open a fresh inode so a retiring player cannot read the next take.
      await fs.unlink(path);
      await this.camera?.configure();
      if (this.dismissed) return;
      this.refreshControls();
      this.phase = 'ready';
      // Start the notice lifetime only after the preview is interactive again.
      if (notice) this.setNotice(notice);
    });
  }

  private touch(event: TouchEvent): void {
    if (this.dismissed) return;
    if (event.type === TouchType.Down) {
      if (this.down || (this.phase !== 'ready' && this.phase !== 'recording')) return;
      if (this.request?.cameraSession) this.setNotice('');
      this.down = true;
      this.held = false;
      if (this.phase === 'ready' && (this.request?.mode === 'photoAndVideo' ||
        (this.request?.cameraSession && this.request.mode === 'videoOnly'))) {
        this.hold = setTimeout(() => {
          if (this.down) { this.held = true; this.record(); }
        }, 350);
      }
    } else if ((event.type === TouchType.Up || event.type === TouchType.Cancel) && this.down) {
      this.down = false;
      clearTimeout(this.hold);
      if (this.held) this.stop();
      else if (event.type === TouchType.Up) {
        if (this.request?.mode === 'videoOnly') {
          if (this.request.cameraSession) { this.setNotice('长按录像，松开结束'); return; }
          if (this.phase === 'recording') this.stop();
          else this.record();
        } else this.takePhoto();
      }
    }
  }

  private takePhoto(): void {
    if (this.phase !== 'ready') return;
    this.phase = 'finishing';
    this.run(async () => {
      await this.camera?.snapshot();
      if (this.dismissed) return;
      if (this.request?.cameraSession) {
        this.phase = 'photo';
        CaptureRoute.holdPhoto(this.request);
      } else {
        this.close('photo');
      }
    });
  }

  private refreshControls(): void {
    this.canFlip = this.camera?.canFlip() || false;
    this.canLight = this.camera?.canLight() || false;
    this.stops = this.camera?.zoomStops() || [];
    this.light = false;
    this.zoom = 1;
  }

  private flip(): void {
    if (this.phase !== 'ready') return;
    if (this.request?.cameraSession) this.setNotice('');
    this.down = false;
    clearTimeout(this.hold);
    this.phase = 'preparing';
    this.run(async () => { await this.camera?.flip(this.request?.mode === 'photoOnly' || this.needsMicrophone); this.refreshControls(); this.phase = 'ready'; });
  }

  private timeLabel(milliseconds: number): string {
    const seconds = Math.max(0, Math.floor(milliseconds / 1000));
    return Math.floor(seconds / 60).toString().padStart(2, '0') + ':' +
      (seconds % 60).toString().padStart(2, '0');
  }

  private hintText(): string {
    if (this.phase === 'preparing') return '正在打开相机…';
    if (this.phase === 'finishing' || this.phase === 'stopping') return '正在保存…';
    if (this.phase === 'recording') {
      const prefix = this.request?.cameraSession ? '松开结束  ' : '';
      return prefix + this.timeLabel(this.elapsed) + ' / ' + this.timeLabel(this.request?.limitMs || 60000);
    }
    if (this.phase === 'permission') return '正在请求麦克风权限…';
    if (this.recordHint) return this.recordHint;
    if (this.request?.mode === 'videoOnly') return this.request.cameraSession ? '长按录像' : '点击开始或结束录制';
    if (this.request?.mode === 'photoOnly') return '轻触拍照';
    return this.request?.cameraSession ? '轻触拍照，长按录像' : '点击拍照，长按录像';
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.Bottom }) {
        XComponent({id: 'livePhotoCamera', type: XComponentType.SURFACE, controller: this.surface})
          .onLoad(() => this.initialize()).width('100%').height('100%')
          .onAreaChange((_old: Area, area: Area) => {
            if (!this.dismissed) this.camera?.resizePreview(vp2px(Number(area.width)), vp2px(Number(area.height)));
          })
        if (this.request?.cameraSession && this.phase === 'photo') {
          Image(fileUri.getUriFromPath(this.request.stillPath))
            .width('100%').height('100%').objectFit(this.previewFit)
        }
        if (this.request?.cameraSession && (this.phase === 'ready' || this.phase === 'recording')) {
          // A dedicated hit target avoids relying on XComponent forwarding gestures.
          Blank().width('100%').height('100%').backgroundColor(Color.Transparent)
            .gesture(PinchGesture({ fingers: 2 })
              .onActionStart(() => { this.pinchStart = this.camera?.zoomRatio() || 1; })
              .onActionUpdate((event: GestureEvent) => {
                if (this.phase === 'ready' || this.phase === 'recording') {
                  this.camera?.setZoom(this.pinchStart * event.scale);
                }
              }))
        }
        if (this.phase === 'review' && this.request) {
          if (this.foreground && !this.replayError) {
            Video({ src: fileUri.getUriFromPath(this.request.videoPath) })
              .width('100%').height('100%').backgroundColor(Color.Black)
              .objectFit(this.previewFit).controls(false).autoPlay(true).loop(true).muted(false)
              .onError(() => { if (this.phase === 'review') this.replayError = true; })
          } else if (this.replayError) {
            Column() {
              Button('重新播放').fontColor('#F5F8F7').backgroundColor('#303738')
                .height(48).onClick(() => { this.replayError = false; })
            }.width('100%').height('100%').justifyContent(FlexAlign.Center)
          }
        }
        MediaIconButton({
          icon: this.phase === 'review' ? $r('sys.symbol.chevron_left') : $r('sys.symbol.xmark'),
          vector: this.request?.cameraSession ? (this.phase === 'review' ?
            $r('app.media.live_photo_back') : $r('app.media.live_photo_close')) : undefined,
          label: this.phase === 'review' ? '返回拍摄' : '关闭相机',
          surface: this.request?.cameraSession ? '#66000000' : '#AA101415',
          action: () => { if (!this.back()) this.close(); }
        }).position({ x: this.closeLeft, y: this.closeTop })
          .visibility(this.phase === 'photo' ? Visibility.Hidden : Visibility.Visible)
        if (this.request?.cameraSession) { this.captureHint() }
        if (!this.request?.cameraSession && this.stops.length > 1 && this.phase === 'ready') {
          Row({ space: 2 }) {
            ForEach(this.stops, (ratio: number) => {
              Button({ type: ButtonType.Circle }) {
                Text(ratio.toString() + '×').fontSize(14).fontWeight(FontWeight.Medium)
                  .fontColor(Color.White)
              }.width(44).height(44).padding(0)
                .backgroundColor(this.zoom === ratio ? MEDIA_ACCENT : Color.Transparent)
                .accessibilityText(ratio.toString() + ' 倍变焦' + (this.zoom === ratio ? '，已选中' : ''))
                .onClick(() => { if (this.camera?.setZoom(ratio)) this.zoom = ratio; })
            }, (ratio: number) => ratio.toString())
          }.justifyContent(FlexAlign.Center).padding(3).borderRadius(26)
            .backgroundColor('#AA101415').margin({ bottom: 12 })
        }
      }.layoutWeight(this.request?.cameraSession && this.previewHeight ? 0 : 1)
        .height(this.request?.cameraSession && this.previewHeight ? this.previewHeight : undefined)
        .width('100%').clip(true)
      if (!this.request?.cameraSession) { this.captureHint() }
      Row() {
        if (this.phase === 'review') {
          Blank()
          Button(this.request?.confirmText || '使用', { type: ButtonType.Normal })
            .fontSize(16).fontWeight(FontWeight.Medium).fontColor(Color.White)
            .backgroundColor(MEDIA_ACCENT).borderRadius(12).height(48)
            .constraintSize({ minWidth: 88, maxWidth: '78%' })
            .padding({ left: 20, right: 20 }).margin({right: 24})
            .onClick(() => this.close('video'))
        } else {
          Row() {
            if (this.canLight && this.phase === 'ready') {
              MediaIconButton({
                icon: this.light ? $r('sys.symbol.flashlight_on') : $r('sys.symbol.flashlight_off'),
                vector: this.request?.cameraSession ? (this.light ?
                  $r('app.media.live_photo_flash') : $r('app.media.live_photo_flash_off')) : undefined,
                label: this.light ? '关闭补光灯' : '打开补光灯',
                color: this.light ? MEDIA_ACCENT : '#F5F8F7',
                action: () => {
                  if (this.request?.cameraSession) this.setNotice('');
                  if (this.camera?.setLight(!this.light)) this.light = !this.light;
                }
              })
            }
          }.layoutWeight(1).padding({left: this.request?.cameraSession ? 34 : 24})
          Stack() {
            if (this.phase === 'recording') {
              Progress({ value: this.elapsed, total: this.request?.limitMs || 60000, type: ProgressType.Ring })
                .width(this.request?.cameraSession ? 80 : 78).aspectRatio(1).color(MEDIA_ACCENT).backgroundColor('#45504E')
                .style({ strokeWidth: this.request?.cameraSession ? 5 : undefined })
            } else {
              Circle().width(this.request?.cameraSession ? 80 : 70).aspectRatio(1).fill(Color.Transparent).stroke(Color.White).strokeWidth(2)
            }
            Circle().width(this.phase === 'recording' ? 28 : (this.request?.cameraSession ? 64 : 57))
              .aspectRatio(1).fill(Color.White)
          }.width(88).height(88).onTouch((event: TouchEvent) => this.touch(event))
            .accessibilityVirtualNode(() => { this.accessibleShutter(); })
          Row() {
            if (this.canFlip && this.phase === 'ready') {
              MediaIconButton({
                icon: $r('sys.symbol.arrow_triangle_2_circlepath_camera'),
                vector: this.request?.cameraSession ? $r('app.media.live_photo_flip') : undefined,
                label: '切换摄像头', action: () => this.flip()
              })
            }
          }.layoutWeight(1).justifyContent(FlexAlign.End).padding({right: this.request?.cameraSession ? 34 : 24})
        }
      }.width('100%').height(this.request?.cameraSession ? this.footerHeight : 104)
        .margin({bottom: this.request?.cameraSession ? 0 : 22})
        .visibility(this.phase === 'photo' ? Visibility.Hidden : Visibility.Visible)
    }.width('100%').height('100%').backgroundColor(Color.Black)
      .onAreaChange((_old: Area, area: Area) => {
        if (this.request?.cameraSession) {
          const available = Number(area.height) - 112 - (this.request.bottomInset?.() || 0);
          this.previewHeight = Math.max(1, Math.min(Number(area.width) * 16 / 9, available));
          this.closeTop = (this.request.topInset?.() || 0) + 8;
          this.closeLeft = (this.request.leftInset?.() || 0) + 12;
          this.footerHeight = Math.max(112, available + 112 - this.previewHeight);
          this.previewFit = Number(area.width) >= this.previewHeight ? ImageFit.Contain : ImageFit.Cover;
        }
      })
  }

  @Builder
  captureHint() {
    Row({ space: 7 }) {
      if (!this.request?.cameraSession && this.phase === 'recording') {
        Circle().width(7).height(7).fill(MEDIA_ACCENT)
      }
      Text(this.hintText())
        .fontSize(14).fontWeight(FontWeight.Medium)
        .fontColor(this.request?.cameraSession ? Color.White : this.phase === 'recording' ? '#F5F8F7' : '#B5C1BF')
        .textAlign(TextAlign.Center)
        .padding(this.request?.cameraSession ? { left: 12, right: 12, top: 5, bottom: 5 } : 0)
        .backgroundColor(this.request?.cameraSession ? '#B3101415' : Color.Transparent)
        .borderRadius(18)
    }.margin({ top: this.request?.cameraSession ? 0 : 8, bottom: this.request?.cameraSession ? 12 : 0 })
      .justifyContent(FlexAlign.Center)
      .visibility(this.phase === 'review' || this.phase === 'photo' ? Visibility.Hidden : Visibility.Visible)
  }

  @Builder
  accessibleShutter() {
    Column() {
      if (this.phase === 'ready' && this.request?.mode !== 'videoOnly') {
        Button('拍照').width(88).height(44).onClick(() => this.takePhoto())
      }
      if (this.request?.mode !== 'photoOnly') {
        Button(this.phase === 'recording' ? '结束录像' : '开始录像')
          .width(88).height(44).enabled(this.phase === 'ready' || this.phase === 'recording')
          .onClick(() => { if (this.phase === 'recording') this.stop(); else this.record(); })
      }
    }
  }
}

@Builder
export function cameraSessionContent() {
  MediaCapture()
}
