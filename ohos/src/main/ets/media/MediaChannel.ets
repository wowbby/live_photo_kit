import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import dataSharePredicates from '@ohos.data.dataSharePredicates';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import picker from '@ohos.file.picker';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';
import window from '@ohos.window';
import { BinaryMessenger, MethodCall, MethodCallHandler, MethodChannel, MethodResult } from '@ohos/flutter_ohos';
import { EssMediaNormalizer } from './EssMediaNormalizer';
import { PhotoWallLibrary, wallAlbumPermission } from './PhotoWallLibrary';
import { PhotoSourceSession } from './PhotoSourceSession';
import { PreviewSession } from './PreviewSession';
import { videoAudioFlag, videoRotation, writeVideoCover } from './VideoFile';
import { CameraCapture, CameraCaptureError } from './CameraCapture';
import { CaptureRoute } from './CaptureRoute';
import { prepareLocalMedia } from './LocalMediaOutput';
import { LocalPairSource, LocalImportError } from './LocalPairSource';

type ChannelValue = string | number | boolean | string[] | Map<string, ChannelValue> | Map<string, ChannelValue>[];

class ImportBudgetError extends Error {
  constructor() { super('媒体缓存超过 256 MiB，请释放已有结果后重试。'); }
}

class ResourceFolder {
  path: string;
  retired: boolean = false;
  activeWriters: number = 0;
  bytes: number = 0;
  constructor(path: string) { this.path = path; }
}

// Reserve capacity before starting async work. Timed-out native requests keep
// their own slots until they settle, even after the inspection has returned.
class PreparationLease {
  capacity: number = 1;
  active: number = 0;
  closed: boolean = false;
}

class CachedInspection {
  folder: ResourceFolder;
  answer: Map<string, ChannelValue>;
  allowLivePhoto: boolean;
  constructor(folder: ResourceFolder, answer: Map<string, ChannelValue>, allowLivePhoto: boolean = true) {
    this.allowLivePhoto = allowLivePhoto;
    this.folder = folder;
    this.answer = answer;
  }
}

class MovingPhotoRequest implements photoAccessHelper.MediaAssetDataHandler<photoAccessHelper.MovingPhoto> {
  private resolve: (photo: photoAccessHelper.MovingPhoto) => void;
  private reject: (reason: Error) => void;

  constructor(resolve: (photo: photoAccessHelper.MovingPhoto) => void, reject: (reason: Error) => void) {
    this.resolve = resolve;
    this.reject = reject;
  }

  // MediaAssetManager invokes the extracted callback without a receiver. Keep
  // the completion closures bound even when native code calls it independently.
  onDataPrepared = (photo: photoAccessHelper.MovingPhoto): void => {
    if (photo === undefined) this.reject(new Error('系统未返回动态资源，请先在图库下载云端原片后重试。'));
    else this.resolve(photo);
  };
}

export class MediaChannel implements MethodCallHandler {
  private static initializedRoots: Set<string> = new Set<string>();
  private static sequence: number = 0;
  private context: common.UIAbilityContext;
  private cameraCapture: CameraCapture;
  private essMedia: EssMediaNormalizer;
  private wallLibrary?: PhotoWallLibrary;
  private channel: MethodChannel;
  // Authorization records represent previously granted URIs, not the current picker selection.
  private selected: Map<string, number> = new Map<string, number>();
  private cache: Map<string, CachedInspection> = new Map<string, CachedInspection>();
  private retainedVersions: Map<ResourceFolder, CachedInspection> = new Map<ResourceFolder, CachedInspection>();
  private initialized: boolean = false;
  private disposed: boolean = false;
  private preparationSlots: number = 0;
  private inspecting: Set<string> = new Set<string>();
  private folders: Set<ResourceFolder> = new Set<ResourceFolder>();
  private pinnedFolder?: ResourceFolder;
  private exportLeases: Map<string, ResourceFolder> = new Map<string, ResourceFolder>();
  private importedPairs: Map<string, string> = new Map<string, string>();
  private importedSizes: Map<string, number> = new Map<string, number>();
  private inlineLeases: Map<string, ResourceFolder> = new Map<string, ResourceFolder>();

  constructor(context: common.UIAbilityContext, messenger: BinaryMessenger) {
    this.context = context;
    this.cameraCapture = new CameraCapture(context);
    this.essMedia = new EssMediaNormalizer(context);
    this.channel = new MethodChannel(messenger, 'live_photo_kit/media');
    this.channel.setMethodCallHandler(this);
  }

  dispose(): void {
    this.disposed = true;
    this.cameraCapture.dispose();
    this.essMedia.dispose();
    this.wallLibrary?.close().catch((): void => {});
    this.channel.setMethodCallHandler(null);
    if (PreviewSession.result) {
      PreviewSession.error = '预览页面已关闭。';
      PreviewSession.finish();
    }
    this.exportLeases.clear();
    this.importedPairs.clear();
    this.importedSizes.clear();
    // Inline readers outlive ability detach until AVPlayer release completes.
    // Their owning closures remain valid and reap retired folders afterward.
    this.selected.clear();
    this.cache.clear();
    for (const folder of this.folders) this.retire(folder);
  }

  authorizePickedUri(uri: string): void {
    // Called after a system picker selection or an explicit per-URI read grant.
    if (!uri.startsWith('file://media/Photo/')) throw new Error('系统返回的照片地址无效。');
    this.pruneAuthorizations();
    this.selected.delete(uri);
    this.selected.set(uri, Date.now());
    while (this.selected.size > 128) {
      const oldest = this.selected.keys().next().value as string;
      this.selected.delete(oldest);
      this.removeCached(oldest);
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    this.handle(call, result).catch((error: BusinessError) => {
      const permission = error.code === 201 || error.code === 13900012;
      result.error(permission ? 'permission_denied' : error instanceof ImportBudgetError ? 'cache_full' : error instanceof LocalImportError ? error.code : 'media_failed', permission ?
        '所选照片的读取授权失效，请重新选择。' : (error.message || '鸿蒙媒体操作失败，请重试。'), null);
    });
  }

  private get photoWall(): PhotoWallLibrary {
    if (!this.wallLibrary) this.wallLibrary = new PhotoWallLibrary(this.context);
    return this.wallLibrary;
  }

  private async handle(call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'wallAlbumPermission':
        result.success(await wallAlbumPermission(this.context, call.argument('request') === true));
        break;
      case 'wallAlbumClose':
        await this.wallLibrary?.close();
        result.success(null);
        break;
      case 'wallAlbums':
        result.success(await this.photoWall.albums(call.argument('albumMode') as string ?? 'photoOnly'));
        break;
      case 'wallAlbumPage':
        result.success(await this.photoWall.page(call.argument('albumId') as string,
          call.argument('offset') as number, call.argument('limit') as number, call.argument('albumMode') as string ?? 'photoOnly'));
        break;
      case 'wallAlbumThumbnail':
        result.success(await this.photoWall.thumbnail(call.argument('id') as string, call.argument('size') as number,
          call.argument('albumMode') as string ?? 'photoOnly'));
        break;
      case 'wallAlbumAuthorize': {
        const uri = call.argument('id') as string;
        const requestId = call.argument('requestId') as string | null;
        const mode = call.argument('albumMode') as string ?? 'photoOnly';
        const visit = typeof requestId === 'string' ? PhotoSourceSession.album(requestId, mode,
          call.argument('maxAssets') as number) : undefined;
        if ((typeof requestId === 'string' && !visit) || !await this.photoWall.isReadable(uri, mode) ||
            this.disposed || (visit && !visit.isCurrent())) {
          result.success(false);
          break;
        }
        if (visit) visit.register(uri, true);
        else this.authorizePickedUri(uri);
        result.success(true);
        break;
      }
      case 'normalizeEssMedia':
        result.success(await this.essMedia.normalize(call.argument('jobId') as string,
          call.argument('role') as string, call.argument('sourcePath') as string, call.argument('outputPath') as string));
        break;
      case 'cancelEssMedia':
        this.essMedia.cancel(call.argument('jobId') as string);
        result.success(null);
        break;
      case 'prepareLocalMedia':
        result.success(await prepareLocalMedia(this.context, {
          sourcePath: call.argument('sourcePath') as string, outputPath: call.argument('outputPath') as string,
          isVideo: call.argument('isVideo') as boolean, imageQuality: call.argument('imageQuality') as number,
          videoQuality: call.argument('videoQuality') as string, maxBytes: call.argument('maxBytes') as number,
          maxWidth: call.argument('maxWidth') as number, maxHeight: call.argument('maxHeight') as number
        }));
        break;
      case 'saveConfirmedMedia':
        result.success(await this.cameraCapture.saveConfirmed(call.argument('sourcePath') as string, call.argument('isVideo') as boolean));
        break;
      case 'releaseCameraCover':
        CaptureRoute.releaseCover(call.argument('sourcePath') as string);
        result.success(null);
        break;
      case 'capturePhoto':
        try {
          result.success(await this.cameraCapture.capture(
            call.argument('destinationPath') as string, call.argument('saveToAlbum') === true,
            call.argument('captureMode') as string, call.argument('videoDestinationPath') as string,
            call.argument('maxRecordingDurationMs') as number, call.argument('reviewVideo') === true,
            call.argument('confirmText') as string || '使用', call.argument('cameraSession') === true,
            call.argument('minRecordingDurationMs') as number || 0));
        } catch (error) {
          const captureError = error as CameraCaptureError;
          result.error(captureError.code || 'capture_failed', captureError.message || '拍照失败，请重试。', null);
        }
        break;
      case 'importLocalPair':
        result.success(await this.importLocalPair(call.argument('stillPath') as string, call.argument('videoPath') as string,
          call.argument('expectedStillSha256') as string, call.argument('expectedVideoSha256') as string,
          call.argument('expectedStillBytes') as number, call.argument('expectedVideoBytes') as number));
        break;
      case 'releaseImportedPair':
        this.releaseImportedPair(call.argument('assetId') as string);
        result.success(null);
        break;
      case 'inspect':
        result.success(await this.inspect(call.argument('assetId') as string, call.argument('refresh') === true, call.argument('allowLivePhoto') !== false));
        break;
      case 'retainResources':
        result.success(this.retainResources(call));
        break;
      case 'releaseResources':
        this.releaseResources(call.argument('token') as string);
        result.success(null);
        break;
      case 'playVideo': {
        if (PreviewSession.result || this.pinnedFolder) throw new Error('已有预览正在播放。');
        const source = new LocalPairSource(call.argument('videoPath') as string, [this.context.filesDir, this.context.cacheDir]);
        // Reserve the route before awaiting the window; a second caller cannot replace its result.
        PreviewSession.begin(result, source.path, '');
        try {
          const host = await window.getLastWindow(this.context);
          if (this.disposed || PreviewSession.result !== result) return;
          await host.getUIContext().getRouter().pushUrl({ url: 'pages/MovingPhotoPreview' });
        } catch (error) {
          if (PreviewSession.result === result) {
            PreviewSession.error = (error as Error).message;
            PreviewSession.finish();
          }
        }
        break;
      }
      case 'preview':
        await this.preview(call, result);
        break;
      case 'getExportDirectory': {
        const directory = `${this.context.filesDir}/exports`;
        await this.ensureDirectory(directory);
        result.success(directory);
        break;
      }
      case 'shareExport':
        await this.saveExport(call.argument('directory') as string, call.argument('bundlePath') as string);
        result.success(null);
        break;
      default:
        result.notImplemented();
    }
  }

  async importLocalPair(stillPath: string, videoPath: string, expectedStillSha256?: string,
    expectedVideoSha256?: string, expectedStillBytes?: number, expectedVideoBytes?: number): Promise<Map<string, ChannelValue>> {
    LocalPairSource.validateExpectations(expectedStillSha256, expectedStillBytes);
    LocalPairSource.validateExpectations(expectedVideoSha256, expectedVideoBytes);
    if (this.disposed || this.preparationSlots >= 4 || this.exportLeases.size + this.inlineLeases.size >= 32) {
      throw new LocalImportError('busy', '媒体准备繁忙或通道已关闭。');
    }
    if (stillPath === videoPath) throw new LocalImportError('invalid_argument', '图片与视频不能相同。');
    const roots = [this.context.filesDir, this.context.cacheDir];
    const sources = [new LocalPairSource(stillPath, roots, expectedStillSha256, expectedStillBytes),
      new LocalPairSource(videoPath, roots, expectedVideoSha256, expectedVideoBytes)];
    if (sources[0].path === sources[1].path || sources[0].info.ino === sources[1].info.ino) {
      throw new LocalImportError('invalid_argument', '图片与视频不能相同。');
    }
    const total = sources[0].info.size + sources[1].info.size;
    let reserved: number = 0;
    this.importedSizes.forEach((size: number) => { reserved += size; });
    if (total + reserved > 256 * 1024 * 1024) throw new ImportBudgetError();
    this.prepareCache();
    this.preparationSlots++;
    const id = `import_${Date.now()}_${++MediaChannel.sequence}`;
    this.importedSizes.set(id, total);
    const folder = new ResourceFolder(`${this.context.cacheDir}/live_photo_originals/${id}`);
    folder.activeWriters++;
    folder.bytes = total;
    this.folders.add(folder);
    try {
      await this.ensureDirectory(folder.path);
      const imagePath = `${folder.path}/image.bin`, moviePath = `${folder.path}/video.bin`;
      const outputs: string[] = [imagePath, moviePath];
      for (let i = 0; i < sources.length; i++) {
        if (this.disposed) throw new Error('媒体通道已关闭。');
        await sources[i].copyTo(outputs[i]);
      }
      const metadata = new Map<string, ChannelValue>();
      await this.validateImage(imagePath, metadata);
      await this.validateVideo(moviePath, metadata);
      if (this.disposed) throw new Error('媒体通道已关闭。');
      const resources = [await this.resource(imagePath, 'image', 'image', this.imageMime(stillPath, metadata)),
        await this.resource(moviePath, 'video', 'video', metadata.get('videoMimeType') as string)];
      for (const resource of resources) resource.set('isOriginal', false);
      const answer = new Map<string, ChannelValue>([
        ['assetId', id], ['platform', 'ohos'], ['format', 'portableMotion'], ['status', 'verified'],
        ['stillPath', imagePath], ['videoPath', moviePath], ['canPreview', true], ['exportReady', true],
        ['resources', resources], ['metadata', metadata]
      ]);
      this.cache.set(id, new CachedInspection(folder, answer));
      const token = `import_lease_${++MediaChannel.sequence}`;
      this.exportLeases.set(token, folder);
      this.importedPairs.set(id, token);
      if (!this.trimCache()) throw new ImportBudgetError();
      return answer;
    } catch (error) {
      this.releaseImportedPair(id);
      this.retire(folder);
      throw error as Error;
    } finally {
      folder.activeWriters--;
      this.preparationSlots--;
      if (folder.retired) this.retire(folder);
    }
  }

  releaseImportedPair(id: string): void {
    this.importedSizes.delete(id);
    const token = this.importedPairs.get(id);
    if (!token) return;
    this.importedPairs.delete(id);
    this.removeCached(id);
    this.releaseResources(token);
  }

  private canRead(uri: string): boolean {
    return this.selected.has(uri) || PhotoSourceSession.allowsEditing(uri);
  }

  private pruneAuthorizations(): void {
    for (const entry of this.selected) {
      if (Date.now() - entry[1] > 24 * 60 * 60 * 1000) {
        this.selected.delete(entry[0]);
        this.removeCached(entry[0]);
      }
    }
  }

  private removeTree(path: string): void {
    try {
      const info = fs.lstatSync(path);
      if (info.isDirectory()) fs.rmdirSync(path);
      else fs.unlinkSync(path);
    } catch (_) { /* Already absent or temporarily held by the system writer. */ }
  }

  private isRetained(folder: ResourceFolder): boolean {
    if (this.pinnedFolder === folder) return true;
    for (const retained of this.inlineLeases.values()) if (retained === folder) return true;
    for (const retained of this.exportLeases.values()) if (retained === folder) return true;
    return false;
  }

  private retire(folder: ResourceFolder): void {
    folder.retired = true;
    if (folder.activeWriters > 0 || this.isRetained(folder)) return;
    this.removeTree(folder.path);
    this.folders.delete(folder);
    this.retainedVersions.delete(folder);
  }

  private removeCached(uri: string): void {
    const cached = this.cache.get(uri);
    this.cache.delete(uri);
    if (!cached) return;
    if (this.isRetained(cached.folder)) this.retainedVersions.set(cached.folder, cached);
    this.retire(cached.folder);
  }

  private prepareCache(): void {
    if (this.initialized) return;
    const root = `${this.context.cacheDir}/live_photo_originals`;
    // Sweep once per process/cache root. A detached channel can still own
    // readers or native writers while a replacement channel is created.
    if (MediaChannel.initializedRoots.has(root)) { this.initialized = true; return; }
    try {
      const info = fs.lstatSync(root);
      if (info.isDirectory()) {
        for (const name of fs.listFileSync(root)) this.removeTree(`${root}/${name}`);
      } else this.removeTree(root);
    } catch (_) { /* First launch has no cache directory. */ }
    MediaChannel.initializedRoots.add(root);
    this.initialized = true;
  }

  private validResource(path: string, folder: ResourceFolder, bytes?: number): boolean {
    if (!path.startsWith(`${folder.path}/`)) return false;
    const name = path.substring(folder.path.length + 1);
    if (!name || name === '.' || name === '..' || name.includes('/') || name.includes('\\')) return false;
    try {
      const root = fs.lstatSync(`${this.context.cacheDir}/live_photo_originals`);
      const parent = fs.lstatSync(folder.path);
      const file = fs.lstatSync(path);
      return root.isDirectory() && parent.isDirectory() && file.isFile() && file.size > 0 &&
        (bytes === undefined || file.size === bytes);
    } catch (_) { return false; }
  }

  private cacheValid(cached: CachedInspection): boolean {
    const resources = cached.answer.get('resources') as Map<string, ChannelValue>[];
    return resources.length > 0 && resources.every((resource: Map<string, ChannelValue>) =>
      this.validResource(resource.get('path') as string, cached.folder, resource.get('bytes') as number));
  }

  private trimCache(): boolean {
    let total = 0;
    // Retired versions held by a live result still occupy their directory.
    for (const folder of this.folders) total += folder.bytes;
    for (const entry of this.cache) {
      if (this.cache.size <= 32 && total <= 256 * 1024 * 1024) break;
      const folder = entry[1].folder;
      if (this.isRetained(folder) || folder.activeWriters > 0) continue;
      total -= folder.bytes;
      this.removeCached(entry[0]);
    }
    return total <= 256 * 1024 * 1024 && this.cache.size <= 32;
  }

  private async inspect(uri: string, refresh: boolean = false, allowLivePhoto: boolean = true): Promise<Map<string, ChannelValue>> {
    if (this.disposed) throw new Error('媒体通道已关闭。');
    this.prepareCache();
    this.pruneAuthorizations();
    if (!this.canRead(uri)) throw new Error('请重新选择并在相册勾选此照片，以获得读取授权。');
    if (this.inspecting.has(uri)) throw new Error('此照片正在读取，请稍后重试。');
    const cached = this.cache.get(uri);
    if (!refresh && cached && cached.allowLivePhoto === allowLivePhoto && cached.answer.get('exportReady') === true && this.cacheValid(cached)) {
      this.cache.delete(uri);
      this.cache.set(uri, cached);
      return cached.answer;
    }
    // A preview retry must not delete its only readable cover before there
    // is a replacement. An incomplete snapshot is never eligible for export
    // or native cache hits. Still return the fresh answer even when empty.
    const keepCover = refresh && allowLivePhoto && cached && cached.answer.get('format') === 'movingPhoto' &&
      cached.answer.get('status') === 'incomplete' && this.cacheValid(cached);
    if (!keepCover) this.removeCached(uri);
    // requestContent cannot be cancelled. Bound outstanding writers even after their callers time out.
    if (this.preparationSlots >= 4) throw new Error('系统仍在结束之前的资源读取，请稍后重试。');
    const preparation = new PreparationLease();
    this.preparationSlots++;
    this.inspecting.add(uri);
    try {
      return await this.readInspection(uri, preparation, allowLivePhoto);
    } catch (error) {
      const failure = error as BusinessError;
      if (failure.code === 201 || failure.code === 13900012) {
        this.selected.delete(uri);
        this.removeCached(uri);
      } else if (!this.canRead(uri)) this.removeCached(uri);
      throw error as Error;
    } finally {
      this.inspecting.delete(uri);
      preparation.closed = true;
      this.preparationSlots -= preparation.capacity - preparation.active;
    }
  }

  private async readInspection(uri: string, preparation: PreparationLease, allowLivePhoto: boolean): Promise<Map<string, ChannelValue>> {
    const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
    const predicates = new dataSharePredicates.DataSharePredicates();
    predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
    const columns: string[] = [photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE,
      photoAccessHelper.PhotoKeys.SIZE, photoAccessHelper.PhotoKeys.WIDTH,
      photoAccessHelper.PhotoKeys.HEIGHT, photoAccessHelper.PhotoKeys.ORIENTATION,
      photoAccessHelper.PhotoKeys.DATE_TAKEN, photoAccessHelper.PhotoKeys.DURATION];
    let asset: photoAccessHelper.PhotoAsset;
    try {
      const fetch = await helper.getAssets({ fetchColumns: columns, predicates: predicates });
      try {
        if (fetch.getCount() === 0) {
          this.selected.delete(uri);
          throw new Error('照片不存在或选择授权已失效，请重新选择。');
        }
        asset = await fetch.getFirstObject();
      } finally {
        fetch.close();
      }
    } finally {
      helper.release();
    }
    const subtype = asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE) as number;
    // OHOS subtype is an enum (MOVING_PHOTO = 3), never the photo_manager Live Photo bit flag 8.
    const video = asset.photoType === photoAccessHelper.PhotoType.VIDEO;
    const moving = !video && subtype === photoAccessHelper.PhotoSubtype.MOVING_PHOTO;
    const deliverPair = moving && allowLivePhoto;
    if (deliverPair && this.preparationSlots < 4) {
      preparation.capacity++;
      this.preparationSlots++;
    }
    const metadata = new Map<string, ChannelValue>([
      ['photoSubtype', subtype], ['sourceUri', uri], ['resourceDelivery', 'HIGH_QUALITY_MODE'],
      ['resourceSemantics', 'Untranscoded bytes exposed by PhotoAccessHelper; library edits may already be applied.']
    ]);
    for (const column of columns) {
      const value = asset.get(column);
      if (typeof value === 'string' || typeof value === 'number' || typeof value === 'boolean') {
        metadata.set(column, value);
      }
    }
    const folder = `${this.context.cacheDir}/live_photo_originals/${Date.now()}_${++MediaChannel.sequence}`;
    const lease = new ResourceFolder(folder);
    this.folders.add(lease);
    try {
      await this.ensureDirectory(folder);
    } catch (error) {
      this.retire(lease);
      throw error as Error;
    }
    // Keep image and video names distinct both in cache and in originals/ exports.
    const name = video ? 'cover.jpg' : `image_${this.safeName(asset.displayName)}`;
    const imagePath = `${folder}/${name}`;
    // Delivery does not establish a container type. Name the video only after
    // AVMetadataExtractor has identified its MIME and validated video tracks.
    let videoPath = `${folder}/paired_video.bin`;
    const resources: Map<string, ChannelValue>[] = [];
    const warnings: string[] = ['资源结构可用不代表真机动态预览或完整导出已经验证。'];
    const answer = new Map<string, ChannelValue>([
      ['assetId', uri], ['platform', 'ohos'], ['format', video ? 'video' : deliverPair ? 'movingPhoto' : 'still'],
      ['status', deliverPair ? 'incomplete' : 'still'], ['displayName', asset.displayName],
      ['resources', resources], ['metadata', metadata], ['warnings', warnings],
      ['canPreview', false], ['exportReady', false]
    ]);
    try {
      if (video) {
        const source = await fs.open(uri, fs.OpenMode.READ_ONLY);
        try {
          if ((await fs.stat(source.fd)).size > 256 * 1024 * 1024) throw new ImportBudgetError();
          await fs.copyFile(source.fd, videoPath);
        } finally { await fs.close(source); }
        await this.validateVideo(videoPath, metadata);
        const mime = metadata.get('videoMimeType') as string;
        const filename = `video.${this.videoExtension(mime)}`;
        await fs.rename(videoPath, `${folder}/${filename}`);
        videoPath = `${folder}/${filename}`;
        await writeVideoCover(videoPath, imagePath);
        const cover = await this.resource(imagePath, name, 'videoCover', 'image/jpeg');
        cover.set('isOriginal', false);
        resources.push(cover, await this.resource(videoPath, filename, 'originalVideo', mime));
        answer.set('stillPath', imagePath);
        answer.set('videoPath', videoPath);
        answer.set('status', 'verified');
        answer.set('canPreview', true);
        answer.set('exportReady', true);
      } else if (deliverPair) {
        const requestStarted = Date.now();
        const photo = await this.requestMovingPhoto(asset);
        metadata.set('movingPhotoRequestMs', Date.now() - requestStarted);
        const failures: BusinessError[] = [];
        let imageResource: Map<string, ChannelValue> | undefined;
        const prepareImage = async (): Promise<void> => {
          const started = Date.now();
          try {
            await this.contentWithTimeout(photo.requestContent(photoAccessHelper.ResourceType.IMAGE_RESOURCE,
              fileUri.getUriFromPath(imagePath)), lease, preparation);
            await this.contentWithTimeout(this.validateImage(imagePath, metadata), lease, preparation);
            imageResource = await this.resource(imagePath, name, 'originalPhoto', this.imageMime(name, metadata));
          } catch (error) { failures.push(error as BusinessError); }
          finally { metadata.set('imagePreparationMs', Date.now() - started); }
        };
        const prepareVideo = async (): Promise<void> => {
          const started = Date.now();
          try {
            await this.contentWithTimeout(photo.requestContent(photoAccessHelper.ResourceType.VIDEO_RESOURCE,
              fileUri.getUriFromPath(videoPath)), lease, preparation);
            await this.contentWithTimeout(this.validateVideo(videoPath, metadata), lease, preparation);
          } catch (error) { failures.push(error as BusinessError); }
          finally { metadata.set('videoPreparationMs', Date.now() - started); }
        };
        metadata.set('resourcePreparationMode', preparation.capacity === 2 ? 'parallel' : 'serial');
        if (preparation.capacity === 2) {
          // Each branch captures its own error: wait for both before retiring
          // their shared directory or retaining the successfully decoded still.
          await Promise.all([prepareImage(), prepareVideo()]);
        } else {
          // Outstanding timed-out work may leave only one slot. Keep that retry
          // usable without exceeding the four-operation native budget.
          await prepareImage();
          if (failures.length === 0) await prepareVideo();
        }
        if (imageResource) {
          resources.push(imageResource);
          answer.set('stillPath', imagePath);
        }
        if (failures.length > 0) {
          // Permission loss invalidates the URI even if the sibling also failed.
          throw (failures.find((failure: BusinessError) => failure.code === 201 || failure.code === 13900012)
            || failures[0]) as Error;
        }
        const videoMime = metadata.get('videoMimeType') as string;
        const videoName = `paired_video.${this.videoExtension(videoMime)}`;
        const namedVideoPath = `${folder}/${videoName}`;
        await fs.rename(videoPath, namedVideoPath);
        videoPath = namedVideoPath;
        resources.push(await this.resource(videoPath, videoName, 'pairedVideo', videoMime));
        answer.set('videoPath', videoPath);
        answer.set('status', 'verified');
        answer.set('canPreview', true);
        answer.set('exportReady', true);
        metadata.set('pairingSource', 'Both resources requested from the same system MovingPhoto object');
      } else {
        if (moving) {
          const photo = await this.requestMovingPhoto(asset);
          await this.contentWithTimeout(photo.requestContent(photoAccessHelper.ResourceType.IMAGE_RESOURCE,
            fileUri.getUriFromPath(imagePath)), lease, preparation);
        } else {
          const source = await fs.open(uri, fs.OpenMode.READ_ONLY);
          try {
            await fs.copyFile(source.fd, imagePath);
          } finally {
            await fs.close(source);
          }
        }
        await this.validateImage(imagePath, metadata);
        resources.push(await this.resource(imagePath, name, 'originalPhoto', this.imageMime(name, metadata)));
        answer.set('stillPath', imagePath);
        answer.set('exportReady', true);
      }
    } catch (error) {
      if (video) { this.retire(lease); throw error as Error; }
      const failure = error as BusinessError;
      if (failure.code === 201 || failure.code === 13900012) {
        this.retire(lease);
        throw failure as Error;
      }
      // requestContent may have written bytes before rejecting. Unregistered bytes must not
      // survive outside the cache's accounting; keep the successfully registered image.
      if (lease.activeWriters === 0 &&
        !resources.some((resource: Map<string, ChannelValue>) => resource.get('role') === 'pairedVideo')) {
        this.removeTree(videoPath);
      }
      answer.set('status', 'incomplete');
      warnings.push(`无法获得完整资源：${failure.message}。云端资源请先在图库下载后重试；不会将单图标记为完整实况。`);
    }
    if (this.disposed || lease.retired || !this.canRead(uri)) {
      this.retire(lease);
      throw new Error('资源读取已失效，请重新选择或重试。');
    }
    let bytes = 0;
    for (const resource of resources) bytes += resource.get('bytes') as number;
    lease.bytes = bytes;
    const entry = new CachedInspection(lease, answer, allowLivePhoto);
    if (bytes > 256 * 1024 * 1024) {
      this.retire(lease);
      throw new LocalImportError('cache_full', '照片原始资源超过 256 MiB 缓存上限，请选择较小的照片。');
    }
    if (this.cacheValid(entry)) {
      this.removeCached(uri);
      this.cache.set(uri, entry);
      if (!this.trimCache() || this.cache.get(uri) !== entry) {
        this.removeCached(uri);
        throw new ImportBudgetError();
      }
    } else {
      this.retire(lease);
      answer.set('canPreview', false);
      answer.set('exportReady', false);
      answer.set('status', 'incomplete');
      answer.set('resources', []);
      answer.delete('stillPath');
      answer.delete('videoPath');
    }
    return answer;
  }

  private async requestMovingPhoto(asset: photoAccessHelper.PhotoAsset): Promise<photoAccessHelper.MovingPhoto> {
    let requestId = '';
    let timedOut = false;
    let timeout = 0;
    try {
      return await new Promise<photoAccessHelper.MovingPhoto>((resolve, reject) => {
        timeout = setTimeout(() => {
          timedOut = true;
          if (requestId.length > 0) {
            photoAccessHelper.MediaAssetManager.cancelRequest(this.context, requestId).catch(() => {});
          }
          reject(new Error('请求原始动态资源超时（60 秒），资源可能尚在云端'));
        }, 60000);
        photoAccessHelper.MediaAssetManager.requestMovingPhoto(this.context, asset, {
          deliveryMode: photoAccessHelper.DeliveryMode.HIGH_QUALITY_MODE
        }, new MovingPhotoRequest(resolve, reject)).then((id: string) => {
          requestId = id;
          if (timedOut) photoAccessHelper.MediaAssetManager.cancelRequest(this.context, id).catch(() => {});
        }).catch((error: BusinessError) => reject(error));
      });
    } finally {
      clearTimeout(timeout);
    }
  }

  private async contentWithTimeout(request: Promise<void>, folder: ResourceFolder,
    preparation: PreparationLease): Promise<void> {
    preparation.active++;
    folder.activeWriters++;
    const tracked = request.finally(() => {
      preparation.active--;
      folder.activeWriters--;
      if (preparation.closed) this.preparationSlots--;
      // A timeout does not cancel the native write. Reap its unique directory once it finally settles.
      if (folder.retired || this.disposed) this.retire(folder);
    });
    let timeout = 0;
    try {
      await Promise.race<void>([tracked, new Promise<void>((resolve, reject) => {
        timeout = setTimeout(() => {
          this.retire(folder);
          reject(new Error('读取动态资源超时（60 秒），请先下载云端原片'));
        }, 60000);
      })]);
    } finally {
      clearTimeout(timeout);
    }
  }

  private async validateImage(path: string, metadata: Map<string, ChannelValue>): Promise<void> {
    const file = await fs.open(path, fs.OpenMode.READ_ONLY);
    let source: image.ImageSource | undefined;
    try {
      source = image.createImageSource(file.fd);
      const info = await source.getImageInfo();
      if (info.size.width <= 0 || info.size.height <= 0) throw new Error('原始图片尺寸无效');
      // Decode a small sample without changing the original file or allocating a full-size bitmap.
      const pixels = await source.createPixelMap({ desiredSize: { width: 32, height: 32 } });
      await pixels.release();
      metadata.set('decodedImageWidth', info.size.width);
      metadata.set('decodedImageHeight', info.size.height);
      if (info.mimeType) metadata.set('imageMimeType', info.mimeType);
    } finally {
      if (source) await source.release();
      await fs.close(file);
    }
  }

  private async validateVideo(path: string, metadata: Map<string, ChannelValue>): Promise<void> {
    const file = await fs.open(path, fs.OpenMode.READ_ONLY);
    let extractor: media.AVMetadataExtractor | undefined;
    try {
      const size = (await fs.stat(file.fd)).size;
      extractor = await media.createAVMetadataExtractor();
      extractor.fdSrc = { fd: file.fd, offset: 0, length: size };
      const info = await extractor.fetchMetadata();
      const duration = Number(info.duration);
      const width = Number(info.videoWidth);
      const height = Number(info.videoHeight);
      const tracks = Number(info.trackCount);
      // Video dimensions + track count identify a video stream; audio-only MP4 is not sufficient.
      if (!(duration > 0 && width > 0 && height > 0 && tracks > 0) ||
        info.hasVideo === 'no' || info.hasVideo === 'false' || info.hasVideo === '0') {
        throw new Error('配对视频缺少有效视频轨道、画面尺寸或时长');
      }
      metadata.set('videoDurationMs', duration);
      metadata.set('videoWidth', width);
      metadata.set('videoHeight', height);
      metadata.set('videoTrackCount', tracks);
      metadata.set('videoHasAudio', info.hasAudio || 'unknown');
      metadata.set('videoOrientation', info.videoOrientation || 'unknown');
      const audio = videoAudioFlag(info.hasAudio);
      const rotation = videoRotation(info.videoOrientation);
      if (audio !== undefined) metadata.set('hasAudio', audio);
      if (rotation !== undefined) metadata.set('rotationDegrees', rotation);
      const mime = (info.mimeType || '').split(';')[0].trim().toLowerCase();
      metadata.set('videoMimeType', mime || 'unknown');
      this.videoExtension(mime);
    } finally {
      if (extractor) await extractor.release();
      await fs.close(file);
    }
  }

  private videoExtension(mime: string): string {
    switch (mime) {
      case 'video/mp4': return 'mp4';
      case 'video/quicktime': return 'mov';
      case 'video/webm': return 'webm';
      case 'video/x-matroska': return 'mkv';
      case 'video/3gpp': return '3gp';
      case 'video/3gpp2': return '3g2';
      case 'video/mpeg': return 'mpeg';
      case 'video/mp2t': return 'ts';
      default: throw new Error(`无法确认配对视频容器类型（${mime || '未知'}），不会假定为 MP4`);
    }
  }

  private findSnapshot(assetId: string, stillPath: string | null, videoPath: string | null): CachedInspection | undefined {
    // The source grant limits new reads. Previously retained exact snapshots stay usable.
    const matches = (entry: CachedInspection): boolean =>
      entry.answer.get('assetId') === assetId && entry.answer.get('stillPath') === stillPath &&
      (entry.answer.get('videoPath') || '') === (videoPath || '');
    const current = this.cache.get(assetId);
    if (current && (this.canRead(assetId) || this.importedPairs.has(assetId)) && matches(current)) return current;
    for (const entry of this.retainedVersions.values()) if (this.isRetained(entry.folder) && matches(entry)) return entry;
    return undefined;
  }

  openRecordedReview(assetId: string, cover: string, path: string): fs.File {
    return this.cameraCapture.openRecordedReview(assetId, cover, path);
  }

  // The closure belongs to this exact MediaChannel instance, including after reattachment.
  retainInlinePreview(assetId: string, stillPath: string, videoPath: string, format: string): () => void {
    if (this.disposed) throw new Error('媒体通道已关闭。');
    this.pruneAuthorizations();
    const cached = this.findSnapshot(assetId, stillPath, videoPath);
    if ((format !== 'movingPhoto' && format !== 'portableMotion') || !cached || cached.answer.get('format') !== format ||
      cached.answer.get('canPreview') !== true || !this.cacheValid(cached)) {
      throw new Error('动态资源已失效或不完整，请重新读取照片。');
    }
    if (this.exportLeases.size + this.inlineLeases.size >= 32) throw new LocalImportError('busy', '已有多个资源正在使用，请释放已有结果后重试。');
    const token = `inline_${Date.now()}_${++MediaChannel.sequence}`;
    this.inlineLeases.set(token, cached.folder);
    return (): void => {
      const folder = this.inlineLeases.get(token);
      this.inlineLeases.delete(token);
      if (folder && folder.retired) this.retire(folder);
    };
  }

  private retainResources(call: MethodCall): string {
    if (this.disposed) throw new Error('媒体通道已关闭。');
    this.pruneAuthorizations();
    const assetId = call.argument('assetId') as string;
    const stillPath = call.argument('stillPath') as string | null;
    const videoPath = call.argument('videoPath') as string | null;
    const cached = this.findSnapshot(assetId, stillPath, videoPath);
    if (!cached || cached.answer.get('exportReady') !== true || !this.cacheValid(cached)) {
      throw new Error('导出资源已失效或不完整，请重新读取照片。');
    }
    if (this.exportLeases.size + this.inlineLeases.size >= 32) throw new LocalImportError('busy', '已有多个导出正在进行，请释放已有结果后重试。');
    const token = `export_${Date.now()}_${++MediaChannel.sequence}`;
    this.exportLeases.set(token, cached.folder);
    return token;
  }

  private releaseResources(token: string): void {
    const folder = this.exportLeases.get(token);
    this.exportLeases.delete(token);
    if (folder && folder.retired) this.retire(folder);
  }

  private async preview(call: MethodCall, result: MethodResult): Promise<void> {
    if (PreviewSession.result || this.pinnedFolder) throw new Error('已有动态预览正在打开。');
    const videoPath = call.argument('videoPath') as string;
    const stillPath = call.argument('stillPath') as string;
    this.pruneAuthorizations();
    const entry = this.findSnapshot(call.argument('assetId') as string, stillPath, videoPath);
    if (!entry || entry.answer.get('canPreview') !== true || !this.cacheValid(entry)) throw new Error('动态资源已失效，请重新读取照片。');
    const folder = entry.folder;
    this.pinnedFolder = folder;
    const release = (): void => {
      this.pinnedFolder = undefined;
      if (folder.retired) this.retire(folder);
    };
    try {
      const hostWindow = await window.getLastWindow(this.context);
      if (this.disposed) throw new Error('媒体通道已关闭。');
      PreviewSession.begin(result, videoPath, stillPath, call.argument('playOnce') === true, release);
      await hostWindow.getUIContext().getRouter().pushUrl({ url: 'pages/MovingPhotoPreview' });
    } catch (error) {
      PreviewSession.result = undefined;
      PreviewSession.onFinish = undefined;
      release();
      throw error as Error;
    }
  }

  private async saveExport(directory: string, bundlePath: string): Promise<void> {
    const root = `${this.context.filesDir}/exports/`;
    if (!directory.startsWith(root) || directory.includes('/../') || !bundlePath) {
      throw new Error('仅支持保存本 Demo 已验证的导出目录。');
    }
    if (!bundlePath.startsWith(`${directory}/`) || bundlePath.includes('/../') || !bundlePath.endsWith('.zip')) {
      throw new Error('导出 ZIP 不在本次导出目录内。');
    }
    // Keep originals/derived/manifest relative paths together in a single portable file.
    const files: string[] = [bundlePath];
    const names: string[] = [];
    for (const path of files) {
      if (!path.startsWith(`${directory}/`) || path.includes('/../') || (await fs.stat(path)).size <= 0) {
        throw new Error('导出资源路径无效或文件为空。');
      }
      names.push(this.safeName(path.substring(path.lastIndexOf('/') + 1)));
    }
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = names;
    const destinations = await new picker.DocumentViewPicker(this.context).save(options);
    if (destinations.length === 0) return; // User cancelled; sandbox export remains intact.
    if (destinations.length !== files.length) throw new Error('系统未提供所有导出文件的保存位置，原始导出仍在应用内。');
    for (let index = 0; index < files.length; index++) {
      const target = await fs.open(destinations[index], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        await fs.copyFile(files[index], target.fd);
        if ((await fs.stat(target.fd)).size !== (await fs.stat(files[index])).size) {
          throw new Error('保存后文件长度不匹配，请重新导出。');
        }
      } finally {
        await fs.close(target);
      }
    }
  }

  private async resource(path: string, name: string, role: string, mime: string): Promise<Map<string, ChannelValue>> {
    const bytes = (await fs.stat(path)).size;
    if (bytes <= 0) throw new Error(`${role} 资源为空`);
    return new Map<string, ChannelValue>([
      ['path', path], ['name', name], ['role', role], ['mimeType', mime], ['bytes', bytes], ['isOriginal', true]
    ]);
  }

  private async ensureDirectory(path: string): Promise<void> {
    if (!await fs.access(path)) await fs.mkdir(path, true);
  }

  private safeName(name: string): string {
    const safe = name.replace(/[\\/:*?"<>|\x00-\x1F]/g, '_');
    return !safe || safe === '.' || safe === '..' ? 'photo.jpg' : safe;
  }

  private imageMime(name: string, metadata?: Map<string, ChannelValue>): string {
    const detected = metadata?.get('imageMimeType');
    if (typeof detected === 'string' && detected.startsWith('image/')) return detected;
    const lower = name.toLowerCase();
    if (lower.endsWith('.avif')) return 'image/avif';
    if (lower.endsWith('.heic')) return 'image/heic';
    if (lower.endsWith('.heif')) return 'image/heif';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'image/jpeg';
  }
}
