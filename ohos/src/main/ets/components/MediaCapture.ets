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
  private started: number = 0;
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
    clearInterval(this.timer);
  }

  private close(type: string = '', error?: Error): void {
    if (this.dismissed) return;
    this.dismissed = true;
    this.result = type;
    this.error = error;
    this.clearTimers();
    this.getUIContext().getRouter().back();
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
      await this.camera?.configure(this.needsMicrophone);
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
    this.recordHint = '';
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
      if (!this.request?.reviewVideo) { this.close('video'); return; }
      if (this.dismissed) return;
      this.phase = 'review';
      this.replayError = false;
      await this.camera?.release();
      if (this.retakeAfterStop && !this.dismissed) this.retake();
    });
  }

  private retake(): void {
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
      this.refreshControls();
      this.phase = 'ready';
    });
  }

  private touch(event: TouchEvent): void {
    if (this.dismissed) return;
    if (event.type === TouchType.Down) {
      if (this.down || (this.phase !== 'ready' && this.phase !== 'recording')) return;
      this.down = true;
      this.held = false;
      if (this.request?.mode === 'photoAndVideo' && this.phase === 'ready') {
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
          if (this.phase === 'recording') this.stop();
          else this.record();
        } else this.takePhoto();
      }
    }
  }

  private takePhoto(): void {
    if (this.phase !== 'ready') return;
    this.phase = 'finishing';
    this.run(async () => { await this.camera?.snapshot(); this.close('photo'); });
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
    this.down = false;
    clearTimeout(this.hold);
    this.phase = 'preparing';
    this.run(async () => { await this.camera?.flip(this.needsMicrophone); this.refreshControls(); this.phase = 'ready'; });
  }

  private timeLabel(milliseconds: number): string {
    const seconds = Math.max(0, Math.floor(milliseconds / 1000));
    return Math.floor(seconds / 60).toString().padStart(2, '0') + ':' +
      (seconds % 60).toString().padStart(2, '0');
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.Bottom }) {
        XComponent({id: 'livePhotoCamera', type: XComponentType.SURFACE, controller: this.surface})
          .onLoad(() => this.initialize()).width('100%').height('100%')
          .onAreaChange((_old: Area, area: Area) => {
            if (!this.dismissed) this.camera?.resizePreview(vp2px(Number(area.width)), vp2px(Number(area.height)));
          })
        if (this.phase === 'review' && this.request) {
          if (this.foreground && !this.replayError) {
            Video({ src: fileUri.getUriFromPath(this.request.videoPath) })
              .width('100%').height('100%').backgroundColor(Color.Black)
              .objectFit(ImageFit.Contain).controls(false).autoPlay(true).loop(true).muted(false)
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
          label: this.phase === 'review' ? '返回拍摄' : '关闭相机',
          surface: '#AA101415', action: () => { if (!this.back()) this.close(); }
        }).position({ x: 12, y: 36 })
        if (this.stops.length > 1 && this.phase === 'ready') {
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
      }.layoutWeight(1).width('100%').clip(true)
      Row({ space: 7 }) {
        if (this.phase === 'recording') {
          Circle().width(7).height(7).fill(MEDIA_ACCENT)
        }
        Text(this.phase === 'preparing' ? '正在打开相机…' :
          (this.phase === 'finishing' || this.phase === 'stopping') ? '正在保存…' :
          this.phase === 'recording' ? this.timeLabel(this.elapsed) + ' / ' + this.timeLabel(this.request?.limitMs || 60000) :
          this.phase === 'permission' ? '正在请求麦克风权限…' :
          this.recordHint || (this.request?.mode === 'videoOnly' ? '点击开始或结束录制' : '点击拍照，长按录像'))
          .fontSize(14).fontWeight(FontWeight.Medium)
          .fontColor(this.phase === 'recording' ? '#F5F8F7' : '#B5C1BF').textAlign(TextAlign.Center)
      }.margin({ top: 8 }).justifyContent(FlexAlign.Center)
        .visibility(this.phase === 'review' ? Visibility.Hidden : Visibility.Visible)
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
                label: this.light ? '关闭补光灯' : '打开补光灯',
                color: this.light ? MEDIA_ACCENT : '#F5F8F7',
                action: () => { if (this.camera?.setLight(!this.light)) this.light = !this.light; }
              })
            }
          }.layoutWeight(1).padding({left: 24})
          Stack() {
            if (this.phase === 'recording') {
              Progress({ value: this.elapsed, total: this.request?.limitMs || 60000, type: ProgressType.Ring })
                .width(78).height(78).color(MEDIA_ACCENT).backgroundColor('#45504E')
            } else {
              Circle().width(70).height(70).fill(Color.Transparent).stroke(Color.White).strokeWidth(2)
            }
            Circle().width(this.phase === 'recording' ? 28 : 57).height(this.phase === 'recording' ? 28 : 57).fill(Color.White)
          }.width(88).height(88).onTouch((event: TouchEvent) => this.touch(event))
            .accessibilityVirtualNode(() => { this.accessibleShutter(); })
          Row() {
            if (this.canFlip && this.phase === 'ready') {
              MediaIconButton({
                icon: $r('sys.symbol.arrow_triangle_2_circlepath_camera'),
                label: '切换摄像头', action: () => this.flip()
              })
            }
          }.layoutWeight(1).justifyContent(FlexAlign.End).padding({right: 24})
        }
      }.width('100%').height(104).margin({bottom: 22})
    }.width('100%').height('100%').backgroundColor(Color.Black)
  }

  @Builder
  accessibleShutter() {
    Column() {
      if (this.phase === 'ready' && this.request?.mode === 'photoAndVideo') {
        Button('拍照').width(88).height(44).onClick(() => this.takePhoto())
      }
      Button(this.phase === 'recording' ? '结束录像' : '开始录像')
        .width(88).height(44).enabled(this.phase === 'ready' || this.phase === 'recording')
        .onClick(() => { if (this.phase === 'recording') this.stop(); else this.record(); })
    }
  }
}
