import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import camera from '@ohos.multimedia.camera';
import cameraPicker from '@ohos.multimedia.cameraPicker';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import image from '@ohos.multimedia.image';
import photoAccessHelper from '@ohos.file.photoAccessHelper';

import abilityAccessCtrl, { Permissions } from '@ohos.abilityAccessCtrl';
import media from '@ohos.multimedia.media';
import { CaptureRoute, CaptureRequest } from './CaptureRoute';
import { cameraSessionContent } from '../components/MediaCapture';
import { videoAudioFlag, videoRotation, writeVideoCover } from './VideoFile';
import { PhotoSourceSession } from './PhotoSourceSession';
import { isOwnedDraftSession, validateDeliveryPath } from './DraftSession';

type CaptureValue = string | number | boolean;

export class CameraCaptureError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; }
}

/** Legacy photo-only capture uses the system camera. Video-capable modes use a private recording session. */
export class CameraCapture {
  // A detached ability must not allow a new picker while the old system UI is alive.
  private static active: boolean = false;
  private disposed: boolean = false;
  private context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) { this.context = context; }
  private request?: CaptureRequest;
  // Keep only the most recently delivered recording. Dart owns and removes
  // the draft; a view opens its own descriptor while this exact file exists.
  private lastRecording: string = '';
  private lastVideoInfo?: fs.Stat;

  openRecordedReview(assetId: string, cover: string, path: string): fs.File {
    if (this.disposed || path !== this.lastRecording ||
        !/^capture-[0-9]+-[0-9]+$/.test(assetId) ||
        !path.endsWith(`/${assetId}.mp4`) || cover !== path.slice(0, -4) + '.jpg') {
      throw new Error('未找到本次录制的视频草稿。');
    }
    this.validateDestination(cover, true);
    this.validateDestination(path, true);
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
    try {
      const info = fs.statSync(file.fd);
      const expected = this.lastVideoInfo;
      if (!expected || !info.isFile() || info.ino !== expected.ino || info.size !== expected.size ||
          info.mtime !== expected.mtime || info.ctime !== expected.ctime ||
          info.mtimeNs !== expected.mtimeNs || info.ctimeNs !== expected.ctimeNs) {
        throw new Error('录制视频已失效。');
      }
      return file;
    } catch (error) {
      fs.closeSync(file);
      throw error as Error;
    }
  }
  dispose(): void {
    this.disposed = true;
    this.lastRecording = '';
    this.lastVideoInfo = undefined;
    this.request?.cancel?.();
  }

  async capture(destinationPath: string, saveToAlbum: boolean, mode: string = 'photoOnly',
    videoPath?: string, limitMs: number = 60000, reviewVideo: boolean = false, confirmText: string = '使用',
    cameraSession: boolean = false, minimumMs: number = 0): Promise<Map<string, CaptureValue> | null> {
    if (this.disposed) throw new CameraCaptureError('capture_cancelled', '拍照页面已关闭。');
    if (CameraCapture.active) throw new CameraCaptureError('busy', '相机正在使用中，请稍后重试。');
    CameraCapture.active = true;
    const sourceVisit = cameraSession ? undefined : PhotoSourceSession.camera(mode);
    let created: boolean = false;
    let delivered: boolean = false;
    let managedVideo: boolean = false;
    let videoDelivered: boolean = false;
    let systemPhotoUri: string = '';
    try {
      if (!destinationPath?.endsWith('.jpg')) throw new CameraCaptureError('invalid_argument', '需要 JPEG 草稿路径。');
      this.validateDestination(destinationPath, false);
      if (camera.getCameraManager(this.context).getSupportedCameras().length === 0) {
        throw new CameraCaptureError('camera_unavailable', '当前设备没有可用相机。');
      }
      if (cameraSession || (mode && mode !== 'photoOnly')) {
        if ((mode !== 'photoAndVideo' && mode !== 'videoOnly' && mode !== 'photoOnly') ||
          !Number.isSafeInteger(minimumMs) || minimumMs < 0 || minimumMs > limitMs || !videoPath?.endsWith('.mp4') ||
          destinationPath.substring(0, destinationPath.lastIndexOf('/')) !== videoPath.substring(0, videoPath.lastIndexOf('/')) ||
          !Number.isSafeInteger(limitMs) || limitMs <= 0) throw new CameraCaptureError('invalid_argument', '录像配置无效。');
        this.validateDestination(videoPath, false);
        const permissions: Permissions[] = ['ohos.permission.CAMERA'];
        if (mode === 'videoOnly') permissions.push('ohos.permission.MICROPHONE');
        // A batched request can still prompt for audio after the user denies camera access.
        const manager = abilityAccessCtrl.createAtManager();
        for (const permission of permissions) {
          const result = await manager.requestPermissionsFromUser(this.context, [permission]);
          this.checkAttached();
          if (sourceVisit && !sourceVisit.isCurrent()) return null;
          if (result.authResults.length !== 1 || result.authResults[0] !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
            throw new CameraCaptureError('permission_denied', mode === 'videoOnly' ? '录像需要相机和麦克风权限。' : '拍摄需要相机权限。');
          }
        }
        this.request = new CaptureRequest(mode, destinationPath, videoPath, limitMs, reviewVideo, confirmText, cameraSession, minimumMs);
        if (sourceVisit) {
          const request = this.request;
          sourceVisit.onEnd = (): void => { request.cancelled = true; request.cancel?.(); };
        }
        created = true;
        managedVideo = true;
        const type = await CaptureRoute.open(this.context, this.request, cameraSession ? wrapBuilder(cameraSessionContent) : undefined);
        this.checkAttached();
        if (!type) return null;
        if (type === 'video') {
          const answer = await this.videoAnswer(videoPath, destinationPath, limitMs, minimumMs);
          if (reviewVideo) answer.set('videoReviewed', true);
          await this.saveIfRequested(answer, videoPath, saveToAlbum, sourceVisit);
          this.checkAttached();
          if (sourceVisit && !sourceVisit.isCurrent()) return null;
          const recordingInfo = fs.statSync(videoPath);
          if (recordingInfo.size !== answer.get('bytes')) throw new CameraCaptureError('capture_failed', '录制视频已发生变化。');
          this.lastVideoInfo = recordingInfo;
          this.lastRecording = videoPath;
          delivered = true;
          videoDelivered = true;
          return answer;
        }
      } else {
        // saveUri must refer to an existing writable file. Omitting it would save
        // directly to the system album even when the caller opted out.
        const provisional = fs.openSync(destinationPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
        created = true;
        fs.closeSync(provisional);
        const saveUri = fileUri.getUriFromPath(destinationPath);
        const saveBySystem = sourceVisit !== undefined && saveToAlbum;
        const profile: cameraPicker.PickerProfile = { cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK };
        if (!saveBySystem) profile.saveUri = saveUri;
        const picked = await cameraPicker.pick(this.context, [cameraPicker.PickerMediaType.PHOTO], profile);
        this.checkAttached();
        // SDK exposes -1 for an unsuccessful picker with no distinct cancellation
        // enum. A no-result dismissal is cancellation; exceptions stay errors.
        if (saveBySystem) {
          if (!sourceVisit?.isCurrent() || picked.resultCode !== 0 || !picked.resultUri) return null;
          if (!picked.resultUri.startsWith('file://media/Photo/')) throw new CameraCaptureError('capture_failed', '相机未返回图库照片。');
          systemPhotoUri = picked.resultUri;
          await this.copyCameraPreview(systemPhotoUri, destinationPath);
        } else {
          if (picked.resultCode === -1 && !picked.resultUri) return null;
          if (picked.resultCode !== 0 || picked.resultUri !== saveUri || picked.mediaType !== cameraPicker.PickerMediaType.PHOTO) {
            throw new CameraCaptureError('capture_failed', '系统相机未返回有效照片。');
          }
        }
      }
      this.validateDestination(destinationPath, true);
      const source = fs.openSync(destinationPath, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
      let answer: Map<string, CaptureValue>;
      try {
        const bytes = fs.statSync(source.fd).size;
        const header = new ArrayBuffer(3);
        const length = fs.readSync(source.fd, header);
        const signature = new Uint8Array(header);
        if (bytes <= 3 || length !== 3 || signature[0] !== 0xff || signature[1] !== 0xd8 || signature[2] !== 0xff) {
          throw new CameraCaptureError('capture_failed', '系统相机未生成有效 JPEG 照片。');
        }
        const decoder = image.createImageSource(source.fd);
        try {
          const info = await decoder.getImageInfo();
          if (info.size.width <= 0 || info.size.height <= 0) throw new CameraCaptureError('capture_failed', '拍摄照片尺寸无效。');
          answer = new Map<string, CaptureValue>([
            ['path', destinationPath], ['mimeType', 'image/jpeg'], ['width', info.size.width],
            ['height', info.size.height], ['bytes', bytes], ['albumSaved', false]
          ]);
        } finally { await decoder.release(); }
      } finally { fs.closeSync(source); }
      this.checkAttached();
      if (systemPhotoUri) {
        answer.set('albumSaved', true);
        sourceVisit?.saved(destinationPath, systemPhotoUri);
      } else {
        await this.saveIfRequested(answer, destinationPath, saveToAlbum, sourceVisit);
      }
      this.checkAttached();
      delivered = true;
      return answer;
    } catch (error) {
      if (error instanceof CameraCaptureError) throw error;
      const nativeError = error as BusinessError;
      const denied = nativeError.code === 201 || nativeError.code === 13900012;
      throw new CameraCaptureError(denied ? 'permission_denied' : 'capture_failed',
        denied ? '系统相机访问被拒绝，请检查系统权限设置。' : (nativeError.message || '拍照失败，请重试。'));
    } finally {
      if (sourceVisit) sourceVisit.onEnd = undefined;
      // Do not delete until the system camera future has settled: it may still
      // be writing. Dart also holds the owning draft session through this future.
      if (cameraSession && !delivered) CaptureRoute.releaseCover(destinationPath);
      if (created && !delivered) {
        try {
          this.validateDestination(destinationPath, true);
          fs.unlinkSync(destinationPath);
        } catch (_) { /* The managed draft owner retries conservative cleanup. */ }
      }
      if (managedVideo && videoPath && !videoDelivered) {
        try { this.validateDestination(videoPath, true); fs.unlinkSync(videoPath); } catch (_) {}
      }
      this.request = undefined;
      CameraCapture.active = false;
    }
  }

  private async videoAnswer(path: string, cover: string, limit: number, minimum: number): Promise<Map<string, CaptureValue>> {
    this.validateDestination(path, true);
    const file = await fs.open(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
    try {
      const bytes = (await fs.stat(file.fd)).size;
      const extractor = await media.createAVMetadataExtractor();
      try {
        extractor.fdSrc = { fd: file.fd, offset: 0, length: bytes };
        const info = await extractor.fetchMetadata();
        const duration = Number(info.duration);
        const width = Number(info.videoWidth);
        const height = Number(info.videoHeight);
        if (!(duration > 0 && duration >= minimum && duration <= limit && width > 0 && height > 0)) {
          throw new CameraCaptureError('capture_failed', '录制视频无效或超出时长限制，请重新拍摄。');
        }
        await writeVideoCover(path, cover);
        const answer = new Map<string, CaptureValue>([['path', path], ['mimeType', 'video/mp4'], ['durationMs', duration],
          ['width', width], ['height', height], ['bytes', bytes], ['albumSaved', false]]);
        const audio = videoAudioFlag(info.hasAudio);
        const rotation = videoRotation(info.videoOrientation);
        if (audio !== undefined) answer.set('hasAudio', audio);
        if (rotation !== undefined) answer.set('rotationDegrees', rotation);
        return answer;
      } finally { await extractor.release(); }
    } finally { await fs.close(file); }
  }

  private async copyCameraPreview(uri: string, path: string): Promise<void> {
    const original = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      const target = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
      try {
        const decoder = image.createImageSource(original.fd);
        try {
          const info = await decoder.getImageInfo();
          if (info.mimeType === 'image/jpeg') {
            await fs.copyFile(original.fd, target.fd);
          } else {
            // Review a JPEG while the native consumer retains the original Photos URI.
            const pixels = await decoder.createPixelMap();
            try {
              const packer = image.createImagePacker();
              try { await packer.packToFile(pixels, target.fd, { format: 'image/jpeg', quality: 90 }); }
              finally { await packer.release(); }
            } finally { await pixels.release(); }
          }
        } finally { await decoder.release(); }
      } finally { fs.closeSync(target); }
    } finally { fs.closeSync(original); }
  }

  private async saveIfRequested(answer: Map<string, CaptureValue>, path: string, save: boolean, visit?: PhotoSourceSession): Promise<void> {
    if (!save) return;
    try {
      const uri = await this.saveToAlbum(path, visit);
      visit?.saved(path, uri);
      answer.set('albumSaved', true);
    } catch (error) {
      answer.set('albumSaveError', (error as Error).message || '未能保存到系统相册。');
    }
  }

  private checkAttached(): void {
    if (this.disposed) throw new CameraCaptureError('capture_cancelled', '拍照页面已关闭。');
  }

  private validateDestination(path: string, exists: boolean): void {
    const invalid = (): CameraCaptureError => new CameraCaptureError('invalid_argument', '拍照目标必须是应用草稿目录中的新 JPEG 文件，且不能包含链接。');
    if (typeof path !== 'string' || (!path.endsWith('.jpg') && !path.endsWith('.mp4')) || path.includes('\\') || path.includes('\u0000')) throw invalid();
    const root = [this.context.filesDir, this.context.cacheDir].find((base: string) => path.startsWith(`${base}/`));
    if (!root) throw invalid();
    const parts = path.substring(root.length + 1).split('/');
    if (parts.some((part: string) => !part || part === '.' || part === '..')) throw invalid();
    // The Dart managed store creates this session and holds it until completion.
    if (parts.length < 3 || parts[parts.length - 3] !== '.photo_kit_drafts' ||
        !parts[parts.length - 2].startsWith('session_')) throw invalid();
    let current = root;
    try {
      if (!fs.lstatSync(root).isDirectory()) throw invalid();
      for (let i = 0; i < parts.length - 1; i++) {
        current += `/${parts[i]}`;
        const info = fs.lstatSync(current);
        if (!info.isDirectory() || info.isSymbolicLink()) throw invalid();
      }
      if (!isOwnedDraftSession(current)) throw invalid();
      if (exists) {
        const info = fs.lstatSync(path);
        if (!info.isFile() || info.isSymbolicLink()) throw invalid();
      } else {
        // lstat detects dangling links as well as regular existing targets.
        let present: boolean = false;
        try { fs.lstatSync(path); present = true; } catch (error) {
          const code = (error as BusinessError).code;
          if (code !== 13900002 && (error as Error).message.indexOf('ENOENT') < 0) throw invalid();
        }
        if (present) throw invalid();
      }
    } catch (_) { throw invalid(); }
  }

  async saveConfirmed(path: string, video: boolean): Promise<boolean> {
    validateDeliveryPath(path, [this.context.filesDir, this.context.cacheDir], video, true);
    await this.saveToAlbum(path, undefined, true);
    return true;
  }

  private async saveToAlbum(path: string, visit?: PhotoSourceSession, confirmed: boolean = false): Promise<string> {
    this.checkAttached();
    if (visit && !visit.isCurrent()) throw new CameraCaptureError('capture_cancelled', '拍摄页面已关闭。');
    const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
    try {
      const config: photoAccessHelper.PhotoCreationConfig = {
        fileNameExtension: path.endsWith('.mp4') ? 'mp4' : path.endsWith('.png') ? 'png' : 'jpg',
        photoType: path.endsWith('.mp4') ? photoAccessHelper.PhotoType.VIDEO : photoAccessHelper.PhotoType.IMAGE
      };
      let uri: string = '';
      // The host can already have write access. Reuse its grant without asking for broad access.
      if (visit && abilityAccessCtrl.createAtManager().checkAccessTokenSync(this.context.applicationInfo.accessTokenId,
        'ohos.permission.WRITE_IMAGEVIDEO') === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        try {
          uri = await helper.createAsset(config.photoType, config.fileNameExtension);
        } catch (error) {
          const code = (error as BusinessError).code;
          if (code !== 201 && code !== 13900012) throw error as Error;
        }
      }
      if (!uri) {
        const authorized = await helper.showAssetsCreationDialog([fileUri.getUriFromPath(path)], [config]);
        if (authorized.length === 1) uri = authorized[0];
      }
      this.checkAttached();
      if (visit && !visit.isCurrent()) throw new CameraCaptureError('capture_cancelled', '拍摄页面已关闭。');
      if (!uri.startsWith('file://media/Photo/')) {
        throw new Error('照片已拍摄，未保存到系统相册。');
      }
      if (confirmed) {
        validateDeliveryPath(path, [this.context.filesDir, this.context.cacheDir], path.endsWith('.mp4'), true);
      } else {
        this.validateDestination(path, true);
      }
      const source = fs.openSync(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
      try {
        const target = fs.openSync(uri, fs.OpenMode.WRITE_ONLY);
        try {
          await fs.copyFile(source.fd, target.fd);
          await fs.fsync(target.fd);
          if (fs.statSync(source.fd).size !== fs.statSync(target.fd).size) throw new Error('相册副本大小不完整。');
        } finally { fs.closeSync(target); }
      } finally { fs.closeSync(source); }
      return uri;
    } finally {
      // A release failure must not turn a confirmed, fully written album copy
      // into a claimed save failure that could encourage duplicate saves.
      try { await helper.release(); } catch (_) {}
    }
  }
}
