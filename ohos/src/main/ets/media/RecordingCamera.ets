import common from '@ohos.app.ability.common';
import camera from '@ohos.multimedia.camera';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';
import fs from '@ohos.file.fs';
import display from '@ohos.display';
import deviceInfo from '@ohos.deviceInfo';
import { BusinessError } from '@ohos.base';
import { CaptureRequest } from './CaptureRoute';

function chooseProfile(profiles: camera.Profile[], width: number, height: number): camera.Profile {
  if (profiles.length === 0) throw new Error('设备没有兼容的取景规格。');
  const score = (p: camera.Profile): number =>
    Math.abs(Math.log((p.size.width / p.size.height) / (width / height))) * 3 +
    Math.abs(Math.log((p.size.width * p.size.height) / (width * height)));
  return profiles.slice().sort((a: camera.Profile, b: camera.Profile) => score(a) - score(b))[0];
}

// Called sequentially by the page, including during cancellation and teardown.
export class RecordingCamera {
  private manager: camera.CameraManager;
  private input?: camera.CameraInput;
  private session?: camera.Session;
  private preview?: camera.PreviewOutput;
  private previewSize?: camera.Size;
  private cameraOrientation: number = 0;
  private viewportWidth: number = 0;
  private viewportHeight: number = 0;
  private output?: camera.VideoOutput;
  private photo?: camera.PhotoOutput;
  private recorder?: media.AVRecorder;
  private file?: fs.File;
  private request: CaptureRequest;
  private controller: XComponentController;
  private front: boolean = false;
  private zoom: number = 1;
  private light: boolean = false;
  private stopped: () => void;
  private failure: (error: Error) => void;

  constructor(context: common.UIAbilityContext, controller: XComponentController, request: CaptureRequest,
    stopped: () => void, failure: (error: Error) => void) {
    this.manager = camera.getCameraManager(context);
    this.controller = controller;
    this.request = request;
    this.stopped = stopped;
    this.failure = failure;
  }

  private device(): camera.CameraDevice {
    const position = this.front ? camera.CameraPosition.CAMERA_POSITION_FRONT : camera.CameraPosition.CAMERA_POSITION_BACK;
    const devices = this.manager.getSupportedCameras();
    const match = devices.find((item: camera.CameraDevice) => item.cameraPosition === position);
    if (match) return match;
    if (!this.front && devices.length > 0) return devices[0];
    throw new Error('当前设备没有可用的摄像头。');
  }

  canFlip(): boolean { return this.manager.getSupportedCameras().some((d: camera.CameraDevice) =>
    d.cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT); }

  zoomStops(): number[] {
    const session = this.session as camera.VideoSession;
    try {
      const range = session.getZoomRatioRange();
      return [0.5, 1, 3].filter((ratio: number) => range.length === 2 && ratio >= range[0] && ratio <= range[1]);
    } catch (_) { return []; }
  }

  setZoom(ratio: number): boolean {
    if (!this.zoomStops().includes(ratio)) return false;
    try {
      (this.session as camera.VideoSession).setZoomRatio(ratio);
      this.zoom = ratio;
      return true;
    } catch (_) { return false; }
  }

  canLight(): boolean {
    try { return (this.session as camera.VideoSession).isFlashModeSupported(camera.FlashMode.FLASH_MODE_ALWAYS_OPEN); }
    catch (_) { return false; }
  }

  setLight(on: boolean): boolean {
    try {
      (this.session as camera.VideoSession).setFlashMode(on ? camera.FlashMode.FLASH_MODE_ALWAYS_OPEN : camera.FlashMode.FLASH_MODE_CLOSE);
      this.light = on;
      return true;
    } catch (_) { return false; }
  }

  async flip(still: boolean = false): Promise<void> {
    await this.release();
    this.front = !this.front;
    await this.configure(still);
  }

  async configure(still: boolean = false, keepSettings: boolean = false): Promise<void> {
    if (!keepSettings) {
      this.zoom = 1;
      this.light = false;
    }
    const device = this.device();
    const scene = still ? camera.SceneMode.NORMAL_PHOTO : camera.SceneMode.NORMAL_VIDEO;
    const capability = this.manager.getSupportedOutputCapability(device, scene);
    this.input = this.manager.createCameraInput(device);
    await this.input.open();
    this.session = still ? this.manager.createSession(camera.SceneMode.NORMAL_PHOTO) :
      this.manager.createSession(camera.SceneMode.NORMAL_VIDEO);
    this.session.beginConfig();
    this.session.addInput(this.input);
    const profiles = capability.videoProfiles.filter((p: camera.VideoProfile) => p.frameRateRange.min <= 30 && p.frameRateRange.max >= 30);
    const videoProfile = still ? undefined : chooseProfile(profiles, 1280, 720) as camera.VideoProfile;
    const width = videoProfile?.size.width || 1280;
    const height = videoProfile?.size.height || 720;
    const matching = capability.previewProfiles.filter((p: camera.Profile) => p.size.width * height === p.size.height * width);
    const pp = chooseProfile(matching.length > 0 ? matching : capability.previewProfiles, width, height);
    this.previewSize = pp.size;
    this.cameraOrientation = device.cameraOrientation;
    this.resizePreview();
    this.preview = this.manager.createPreviewOutput(pp, this.controller.getXComponentSurfaceId());
    this.session.addOutput(this.preview);
    if (still) {
      const photos = capability.photoProfiles.filter((item: camera.Profile) => item.format === camera.CameraFormat.CAMERA_FORMAT_JPEG);
      const profile = chooseProfile(photos, 3264, 2448);
      this.photo = this.manager.createPhotoOutput(profile);
      this.session.addOutput(this.photo);
    } else if (videoProfile) {
      const size = videoProfile.size;
      this.file = await fs.open(this.request.videoPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
      this.recorder = await media.createAVRecorder();
      const config: media.AVRecorderConfig = {
        audioSourceType: media.AudioSourceType.AUDIO_SOURCE_TYPE_MIC,
        videoSourceType: media.VideoSourceType.VIDEO_SOURCE_TYPE_SURFACE_YUV,
        profile: {
          fileFormat: media.ContainerFormatType.CFT_MPEG_4,
          videoCodec: media.CodecMimeType.VIDEO_AVC, videoBitrate: 2500000, videoFrameRate: 30,
          videoFrameWidth: size.width, videoFrameHeight: size.height,
          audioCodec: media.CodecMimeType.AUDIO_AAC, audioChannels: 1, audioBitrate: 96000, audioSampleRate: 48000
        },
        url: `fd://${this.file.fd}`
      };
      if (deviceInfo.sdkApiVersion >= 18) config.maxDuration = Math.ceil(this.request.limitMs / 1000);
      this.recorder.on('stateChange', (state: media.AVRecorderState) => {
        if (state === 'stopped') this.stopped();
      });
      this.recorder.on('error', (error: BusinessError) => this.failure(error));
      await this.recorder.prepare(config);
      this.output = this.manager.createVideoOutput(videoProfile, await this.recorder.getInputSurface());
      this.session.addOutput(this.output);
    }
    await this.session.commitConfig();
    await this.session.start();
    const controls = this.session as camera.VideoSession;
    const range = controls.getZoomRatioRange();
    if (range.length === 2 && this.zoom >= range[0] && this.zoom <= range[1]) controls.setZoomRatio(this.zoom);
    const flash = !this.light ? camera.FlashMode.FLASH_MODE_CLOSE :
      still ? camera.FlashMode.FLASH_MODE_OPEN : camera.FlashMode.FLASH_MODE_ALWAYS_OPEN;
    if (controls.isFlashModeSupported(flash)) controls.setFlashMode(flash);
  }

  private rotation(): number { return display.getDefaultDisplaySync().rotation * 90; }

  resizePreview(width: number = this.viewportWidth, height: number = this.viewportHeight): void {
    this.viewportWidth = width;
    this.viewportHeight = height;
    const size = this.previewSize;
    if (!size || width <= 0 || height <= 0) return;
    // The camera stream already carries its transform. The surface rectangle
    // is in display pixels and must match the frame after that transform.
    const swapAxes = (this.cameraOrientation + this.rotation()) % 180 === 90;
    const frameWidth = swapAxes ? size.height : size.width;
    const frameHeight = swapAxes ? size.width : size.height;
    const scale = Math.min(width / frameWidth, height / frameHeight);
    const surfaceWidth = Math.max(1, Math.round(frameWidth * scale));
    const surfaceHeight = Math.max(1, Math.round(frameHeight * scale));
    this.controller.setXComponentSurfaceRect({
      surfaceWidth, surfaceHeight,
      offsetX: Math.round((width - surfaceWidth) / 2),
      offsetY: Math.round((height - surfaceHeight) / 2)
    });
  }

  async start(): Promise<void> {
    if (!this.recorder || !this.output) throw new Error('录像未就绪。');
    await this.recorder.updateRotation(this.output.getVideoRotation(this.rotation()));
    await this.output.start();
    await this.recorder.start();
  }

  async stop(): Promise<void> {
    if (!this.recorder || !this.output) throw new Error('录像未开始。');
    if (this.recorder.state !== 'stopped') await this.recorder.stop();
    await this.output.stop();
  }

  async snapshot(): Promise<void> {
    // Query still-specific capabilities instead of assuming the video session
    // supports a concurrent full-resolution image stream.
    await this.release();
    await this.configure(true, true);
    const photo = this.photo as camera.PhotoOutput;
    await new Promise<void>((resolve, reject) => {
      let expired = false;
      const timeout = setTimeout(() => { expired = true; reject(new Error('拍照超时，请重试。')); }, 10000);
      photo.on('photoAvailable', async (error: BusinessError, result: camera.Photo) => {
        clearTimeout(timeout);
        if (error) { reject(error); return; }
        try {
          if (expired) return;
          const component = await result.main.getComponent(image.ComponentType.JPEG);
          const output = await fs.open(this.request.stillPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW);
          try {
            if (await fs.write(output.fd, component.byteBuffer) !== component.byteBuffer.byteLength) throw new Error('照片写入不完整。');
          } finally { await fs.close(output); }
          resolve();
        } catch (failure) { reject(failure as Error); }
        finally { await result.release(); }
      });
      photo.capture({ rotation: photo.getPhotoRotation(this.rotation()) }).catch((error: Error) => {
        expired = true;
        clearTimeout(timeout);
        reject(error);
      });
    });
  }

  async release(): Promise<void> {
    this.previewSize = undefined;
    if (this.recorder) {
      this.recorder.off('error');
      this.recorder.off('stateChange');
      await this.recorder.release().catch(() => {});
    }
    if (this.session) await this.session.stop().catch(() => {});
    if (this.output) await this.output.release().catch(() => {});
    if (this.preview) await this.preview.release().catch(() => {});
    if (this.photo) await this.photo.release().catch(() => {});
    if (this.session) await this.session.release().catch(() => {});
    if (this.input) await this.input.close().catch(() => {});
    if (this.file) await fs.close(this.file).catch(() => {});
    this.recorder = undefined;
    this.input = undefined;
    this.file = undefined;
    this.session = undefined;
    this.preview = undefined;
    this.photo = undefined;
    this.output = undefined;
  }
}
