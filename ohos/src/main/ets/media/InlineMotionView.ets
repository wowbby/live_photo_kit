import common from '@ohos.app.ability.common';
import fileUri from '@ohos.file.fileuri';
import fs from '@ohos.file.fs';
import media from '@ohos.multimedia.media';
import {
  BinaryMessenger, MethodCall, MethodCallHandler, MethodChannel, MethodResult,
  PlatformView, PlatformViewFactory, StandardMessageCodec
} from '@ohos/flutter_ohos';
import { Params } from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformView';
import { MediaChannel } from './MediaChannel';
import { InlineMotionSession } from './InlineMotionSession';

export class InlineMotionFactory extends PlatformViewFactory {
  private getContext: () => common.UIAbilityContext;
  private messenger: BinaryMessenger;
  private getMedia: () => MediaChannel;
  private views: InlineMotionView[] = [];

  constructor(getContext: () => common.UIAbilityContext, messenger: BinaryMessenger,
    getMedia: () => MediaChannel) {
    super(StandardMessageCodec.INSTANCE);
    this.getContext = getContext;
    this.messenger = messenger;
    this.getMedia = getMedia;
  }

  create(_context: common.Context, viewId: number, args: Object): PlatformView {
    let view: InlineMotionView;
    let release: () => void = (): void => {};
    try {
      this.getContext(); // Reject creation while the ability is detached.
      const params = args as Map<string, string | boolean>;
      const recording = params.get('recordedReview') === true;
      const assetId = params.get('assetId');
      const stillPath = params.get('stillPath');
      const videoPath = params.get('videoPath');
      const format = params.get('format');
      if (typeof assetId !== 'string' || typeof stillPath !== 'string' ||
        typeof videoPath !== 'string' || typeof format !== 'string') {
        throw new Error('动态预览参数无效。');
      }
      if (recording) {
        if (format !== 'video') throw new Error('录制预览参数无效。');
        const file = this.getMedia().openRecordedReview(assetId, stillPath, videoPath);
        release = (): void => { fs.closeSync(file); };
        view = new InlineMotionView(this.messenger, viewId, stillPath, videoPath, release, '', file.fd);
      } else {
        release = this.getMedia().retainInlinePreview(assetId, stillPath, videoPath, format);
        view = new InlineMotionView(this.messenger, viewId, stillPath, videoPath, release);
      }
    } catch (error) {
      release();
      // Platform creation errors bypass Dart's onCreated callback. Preserve the
      // per-view channel but mount no media; play delivers the error normally.
      view = new InlineMotionView(this.messenger, viewId, '', '', (): void => {},
        (error as Error).message || '动态资源不可用，请重新读取照片。');
    }
    this.views = this.views.filter((existing: InlineMotionView) => !existing.isDisposed());
    this.views.push(view);
    return view;
  }

  stopViews(): void { for (const view of this.views) view.stop(); }
  disposeViews(): void {
    for (const view of this.views) view.dispose();
    this.views = [];
  }
}

class InlineMotionView extends PlatformView implements MethodCallHandler {
  readonly controller: MotionSurfaceController;
  readonly surfaceName: string;
  readonly session: InlineMotionSession;
  readonly stillUri: string;
  readonly videoUri: string;
  readonly creationError: string;
  private channel: MethodChannel;
  private release: () => void;
  private disposed: boolean = false;
  private resourcesReleased: boolean = false;
  private videoPath: string;
  private player?: media.AVPlayer;
  private playerGeneration: number = 0;
  private surfaceId: string = '';
  private file?: fs.File;
  private recordingFd?: number;
  private creating?: Promise<void>;
  private preparing: boolean = false;
  private prepared: boolean = false;
  private wantPlay: boolean = false;
  private frameAvailable: boolean = false;
  private playGeneration: number = 0;
  private viewportWidth: number = 0;
  private viewportHeight: number = 0;
  private layoutListener?: (width: number, height: number) => void;

  constructor(messenger: BinaryMessenger, viewId: number, stillPath: string, videoPath: string,
    release: () => void, creationError: string = '', recordingFd?: number) {
    super();
    this.release = release;
    this.recordingFd = recordingFd;
    this.creationError = creationError;
    this.videoPath = videoPath;
    this.surfaceName = `live_photo_motion_${viewId}`;
    this.controller = new MotionSurfaceController(this);
    this.stillUri = creationError ? '' : fileUri.getUriFromPath(stillPath);
    this.videoUri = creationError ? '' : fileUri.getUriFromPath(videoPath);
    this.session = new InlineMotionSession((): void => this.startPlayback(),
    (): void => this.pausePlayback(),
    (): void => { if (!this.disposed) this.channel.invokeMethod('ready', null); },
    recordingFd === undefined ? (): void => this.recoverPlayback() : undefined);
    this.channel = new MethodChannel(messenger, `live_photo_kit/inline_motion/${viewId}`);
    this.channel.setMethodCallHandler(this);
  }

  getView(): WrappedBuilder<[Params]> { return new WrappedBuilder(inlineMotionBuilder); }
  isDisposed(): boolean { return this.disposed; }
  stop(): void { this.session.stop(); }
  onFlutterViewDetached(): void { this.stop(); }
  onInactive(): void { this.stop(); }

  surfaceCreated(surfaceId: string): void {
    if (this.disposed || this.creationError || this.creating || !surfaceId) return;
    this.surfaceId = surfaceId;
    this.creating = this.createPlayer();
  }

  private async createPlayer(): Promise<void> {
    const generation = ++this.playerGeneration;
    const active = (): boolean => !this.disposed && generation === this.playerGeneration;
    try {
      const player = await media.createAVPlayer();
      this.player = player;
      player.on('stateChange', (state: media.AVPlayerState): void => {
        // Native release may reject before its terminal state arrives. Retain
        // ownership until this state confirms no decoder still uses the files.
        if (state === 'released' && this.disposed && this.player === player) { this.releaseResources(); return; }
        if (!active()) return;
        try {
        if (state === 'initialized' && !this.preparing) {
          this.preparing = true;
          player.surfaceId = this.surfaceId;
          player.prepare().catch((): void => { if (active()) this.failPlayback(); });
        } else if (state === 'prepared' && !this.prepared) {
          this.prepared = true;
          player.loop = this.recordingFd !== undefined;
          player.setVolume(this.recordingFd !== undefined ? 1 : 0);
          // FIT stretches to the surface. Size that surface to contain the video
          // on API17 too, without depending on API20 SCALED_ASPECT support.
          player.videoScaleType = media.VideoScaleType.VIDEO_SCALE_TYPE_FIT;
          this.updateSurfaceRect();
          this.session.prepared();
        } else if (state === 'completed') {
          this.wantPlay = false;
          this.session.completed();
        } else if (state === 'error') this.failPlayback();
        } catch (_) { this.failPlayback(); }
      });
      player.on('startRenderFrame', (): void => {
        if (!active()) return;
        this.frameAvailable = true;
        if (this.wantPlay) this.session.rendered();
      });
      player.on('timeUpdate', (milliseconds: number): void => {
        if (active() && this.wantPlay && player.state === 'playing') {
          this.session.update(milliseconds / 1000);
        }
      });
      player.on('error', (): void => { if (active()) this.failPlayback(); });
      if (this.disposed) return;
      // A dedicated FD needs no network permission and must outlive the player.
      let fd = this.recordingFd;
      if (fd === undefined) {
        if (!this.file) this.file = await fs.open(this.videoPath, fs.OpenMode.READ_ONLY);
        fd = this.file.fd;
      }
      if (this.disposed) return;
      const size = (await fs.stat(fd)).size;
      if (this.disposed) return;
      player.fdSrc = { fd: fd, offset: 0, length: size };
    } catch (_) { this.failPlayback(); }
  }

  private recoverPlayback(): void {
    const player = this.player;
    if (!player || this.disposed) { this.failPlayback(); return; }
    // No frame reached Flutter. Keep the same surface, FD and snapshot lease,
    // invalidate the old callbacks, then replace the decoder, never in parallel.
    this.playerGeneration++;
    this.playGeneration++;
    this.wantPlay = false;
    this.frameAvailable = false;
    this.preparing = false;
    this.prepared = false;
    this.creating = this.replacePlayer(player);
  }

  private async replacePlayer(player: media.AVPlayer): Promise<void> {
    try { await player.release(); } catch (_) { this.failPlayback(); return; }
    this.player = undefined;
    if (!this.disposed && this.session.awaitingFrame()) await this.createPlayer();
  }

  private startPlayback(): void {
    const player = this.player;
    if (this.disposed || !player) return;
    this.wantPlay = true;
    const generation = ++this.playGeneration;
    const owner = this.playerGeneration;
    player.play().then((): void => {
      // A background/stop event can arrive while native play is in flight.
      if (!this.disposed && owner === this.playerGeneration && !this.wantPlay) this.pausePlayback();
    }).catch((): void => { if (generation === this.playGeneration) this.failPlayback(); });
    if (this.frameAvailable) this.session.rendered();
  }

  private pausePlayback(): void {
    this.wantPlay = false;
    this.playGeneration++;
    const player = this.player;
    if (this.prepared && player?.state === 'playing') player.pause().catch(() => {});
  }

  private failPlayback(): void { if (!this.disposed) this.session.failed(); }

  resize(width: number, height: number): void {
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) return;
    this.viewportWidth = width;
    this.viewportHeight = height;
    this.updateSurfaceRect();
  }

  setLayoutListener(listener: ((width: number, height: number) => void) | undefined): void {
    this.layoutListener = this.disposed ? undefined : listener;
    this.updateSurfaceRect();
  }

  private updateSurfaceRect(): void {
    const player = this.player;
    if (this.disposed || !this.prepared || !player || player.width <= 0 || player.height <= 0 ||
      this.viewportWidth <= 0 || this.viewportHeight <= 0) return;
    const scale = Math.min(this.viewportWidth / player.width, this.viewportHeight / player.height);
    const width = player.width * scale;
    const height = player.height * scale;
    this.layoutListener?.(width, height);
    // AVPlayer rotates surface offsets with the video's preferred transform.
    // Center the XComponent in ArkUI instead; its surface must start at (0, 0).
    try { this.controller.setXComponentSurfaceRect({
      offsetX: 0, offsetY: 0,
      surfaceWidth: width, surfaceHeight: height
    }); } catch (_) { this.failPlayback(); }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.layoutListener = undefined;
    this.session.dispose();
    this.channel.setMethodCallHandler(null);
    this.releaseNative();
  }

  private async releaseNative(): Promise<void> {
    await this.creating;
    const player = this.player;
    if (player) {
      try { await player.release(); }
      catch (_) {
        // If release failed, retain the FD and snapshot rather than removing
        // resources a native decoder may still be reading.
        if (player.state !== 'released') return;
      }
    }
    await this.releaseResources();
  }

  private async releaseResources(): Promise<void> {
    if (this.resourcesReleased) return;
    this.resourcesReleased = true;
    this.player = undefined;
    if (this.file) {
      try { await fs.close(this.file); } catch (_) {}
      this.file = undefined;
    }
    this.release();
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'play':
        if (this.creationError) result.error('preview_failed', this.creationError, null);
        else this.session.play(result);
        break;
      case 'stop': this.stop(); result.success(null); break;
      default: result.notImplemented();
    }
  }
}

class MotionSurfaceController extends XComponentController {
  private view: InlineMotionView;
  constructor(view: InlineMotionView) { super(); this.view = view; }
  onSurfaceCreated(surfaceId: string): void { this.view.surfaceCreated(surfaceId); }
  onSurfaceDestroyed(_surfaceId: string): void { this.view.dispose(); }
}

@Builder
function inlineMotionBuilder(params: Params) {
  NativeVideo({ view: params.platformView as InlineMotionView })
}

// TEXTURE participates in BuilderNode texture export into Flutter. AVPlayer's
// real first-frame event avoids ArkUI Video's whole-second progress granularity.
@Component
struct NativeVideo {
  view: InlineMotionView | null = null;
  @State surfaceWidth: Length = '100%';
  @State surfaceHeight: Length = '100%';

  aboutToAppear(): void {
    this.view?.setLayoutListener((width: number, height: number): void => {
      this.surfaceWidth = px2vp(width);
      this.surfaceHeight = px2vp(height);
    });
  }

  aboutToDisappear(): void {
    this.view?.setLayoutListener(undefined);
    this.view?.stop();
  }

  build() {
    if (this.view && !this.view.creationError) {
      Stack({ alignContent: Alignment.Center }) {
        XComponent({ id: this.view.surfaceName, type: XComponentType.TEXTURE, controller: this.view.controller })
          .width(this.surfaceWidth)
          .height(this.surfaceHeight)
          .backgroundColor(Color.Black)
      }
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Black)
        .onAreaChange((_oldArea: Area, area: Area) => {
          this.view?.resize(vp2px(Number(area.width)), vp2px(Number(area.height)));
        })
    }
  }
}
