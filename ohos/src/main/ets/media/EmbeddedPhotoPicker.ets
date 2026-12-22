import common from '@ohos.app.ability.common';
import { PathShape } from '@ohos.arkui.shape';
import { BusinessError } from '@ohos.base';
import deviceInfo from '@ohos.deviceInfo';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import media from '@ohos.multimedia.media';
import { AlbumInfo, AlbumPickerComponent, AlbumPickerOptions } from '@ohos.file.AlbumPickerComponent';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import {
  BaseItemInfo, DataType, ErrorCallback, PhotoPickerComponent, PickerController,
  PickerError, PickerOptions, PickerColorMode, PhotoBrowserChangeStartCallback, PhotoBrowserRange,
  PhotoBrowserUIElement, SelectMode
} from '@ohos.file.PhotoPickerComponent';
import {
  BinaryMessenger, MethodCall, MethodCallHandler, MethodChannel, MethodResult,
  PlatformView, PlatformViewFactory, StandardMessageCodec
} from '@ohos/flutter_ohos';
import { Params } from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformView';

import { PhotoSourceSession } from './PhotoSourceSession';
import { isOwnedDraftSession } from './DraftSession';
import { MEDIA_ACCENT } from './MediaColors';

type PickerValue = string | number | boolean | string[] | null;
const PICKER_OVERLAY_VIEW = 'livePhotoPickerOverlayView';
const PICKER_OVERLAY_VIEWPORT = 'livePhotoPickerOverlayViewport';
const PICKER_PAGE_VISIBLE = 'livePhotoPickerPageVisible';
const ALBUM_CHOOSER_OWNER = 'livePhotoAlbumChooserOwner';
const RECENT_ALBUM = '最近项目';
let nextOverlayOwner: number = 0;

class PhotoPickerViewport {
  left: number = 0;
  top: number = 0;
  width: number = 1;
  height: number = 1;
  visible: boolean = false;

  interactive: boolean = true;
  cardScrim: string = '#61000000';
  // SVG clip commands use physical px, just like the Flutter viewport.
  cardCutout: string = '';

  constructor(left: number = 0, top: number = 0, width: number = 1, height: number = 1,
    visible: boolean = false, interactive: boolean = true) {
    this.left = left;
    this.top = top;
    this.width = width;
    this.height = height;
    this.visible = visible;
    this.interactive = interactive;
  }

  setCard(left: number, top: number, width: number, height: number, radius: number): void {
    if (this.interactive || ![left, top, width, height, radius].every((n: number) => Number.isFinite(n)) ||
        width <= 0 || height <= 0) return;
    const right = left + width;
    const bottom = top + height;
    const r = Math.max(0, Math.min(radius, width / 2, height / 2));
    // Opposite winding cuts just the rounded Flutter card out of the system
    // picker. Preserve the same native component, thumbnails and scroll offset.
    this.cardCutout = `M 0 0 H ${this.width} V ${this.height} H 0 Z ` +
      `M ${left + r} ${top} A ${r} ${r} 0 0 0 ${left} ${top + r} V ${bottom - r} ` +
      `A ${r} ${r} 0 0 0 ${left + r} ${bottom} H ${right - r} ` +
      `A ${r} ${r} 0 0 0 ${right} ${bottom - r} V ${top + r} ` +
      `A ${r} ${r} 0 0 0 ${right - r} ${top} Z`;
  }
}

function checkedUris(value: Object | null | undefined, maximum: number): string[] {
  if (!Array.isArray(value)) throw new Error('照片选择数据无效。');
  const uris: string[] = [];
  for (const uri of value as string[]) {
    if (typeof uri !== 'string' || !uri.startsWith('file://media/Photo/')) {
      throw new Error('照片地址无效，请重新选择。');
    }
    if (!uris.includes(uri)) uris.push(uri);
  }
  if (uris.length > maximum) throw new Error(`最多选择 ${maximum} 张照片。`);
  return uris;
}

export class EmbeddedPhotoPickerFactory extends PlatformViewFactory {
  private getContext: () => common.UIAbilityContext;
  private views: EmbeddedPhotoPickerView[] = [];
  private messenger: BinaryMessenger;
  private authorizePickedUri: (uri: string) => void;

  constructor(getContext: () => common.UIAbilityContext, messenger: BinaryMessenger,
    authorizePickedUri: (uri: string) => void) {
    super(StandardMessageCodec.INSTANCE);
    this.getContext = getContext;
    this.messenger = messenger;
    this.authorizePickedUri = authorizePickedUri;
  }

  disposeViews(): void {
    for (const view of this.views) view.dispose();
    this.views = [];
  }

  create(_context: common.Context, viewId: number, args: Object): PlatformView {
    const parameters = args as Map<string, PickerValue>;
    const maxAssets = parameters.get('maxAssets') as number;
    const hostAlbum = typeof parameters.get('selectionRequestId') === 'string';
    const limit = hostAlbum ? 500 : 9;
    if (!Number.isInteger(maxAssets) || maxAssets < 1 || maxAssets > limit) {
      throw new Error(`照片选择上限必须为 1 到 ${limit} 张。`);
    }
    const uris = checkedUris(parameters.get('selectedUris'), maxAssets);
    this.views = this.views.filter((view: EmbeddedPhotoPickerView) => !view.isDisposed());
    const view = new EmbeddedPhotoPickerView(this.getContext(), this.messenger, viewId,
      maxAssets, uris, this.authorizePickedUri, parameters);
    this.views.push(view);
    return view;
  }
}

class EmbeddedPhotoPickerView extends PlatformView implements MethodCallHandler {
  readonly overlayOwner: string;
  readonly controller: PickerController = new PickerController();
  readonly options: PickerOptions;
  readonly albumOptions: AlbumPickerOptions = new AlbumPickerOptions();
  private albumName: string = RECENT_ALBUM;
  private requestedBrowserUri: string | null = null;
  private context: common.UIAbilityContext;
  private visit?: PhotoSourceSession;
  private channel: MethodChannel;
  private maximum: number;
  private uris: string[];
  private inPreview: boolean = false;
  private minVideoSeconds: number = 0;
  private maxVideoSeconds: number = 0;
  private pendingVideo: string | null = null;
  private videoRevision: number = 0;
  private browserUri: string | null = null;
  private browserMotion: boolean = false;
  private ready: boolean = false;
  private disposed: boolean = false;
  private viewport: PhotoPickerViewport = new PhotoPickerViewport();
  private authorizePickedUri: (uri: string) => void;

  constructor(context: common.UIAbilityContext, messenger: BinaryMessenger, viewId: number,
    maximum: number, uris: string[], authorizePickedUri: (uri: string) => void, parameters: Map<string, PickerValue>) {
    super();
    this.overlayOwner = `${viewId}:${++nextOverlayOwner}`;
    this.context = context;
    this.maximum = maximum;
    this.uris = uris.slice();
    this.channel = new MethodChannel(messenger, `live_photo_kit/photo_picker/${viewId}`);
    this.channel.setMethodCallHandler(this);
    this.options = new PickerOptions();
    const mode = parameters.get('albumMode') || 'photoOnly';
    const requestId = parameters.get('selectionRequestId');
    if (typeof requestId === 'string') {
      this.visit = PhotoSourceSession.album(requestId, String(mode), maximum);
      const editable = parameters.get('editableAlbum') === true;
      if (editable && !this.visit) throw new Error('图片选择会话已失效，请重新打开相册。');
      // Scope H5 grants to this visit, without evicting the ordinary picker’s authorization cache.
      this.authorizePickedUri = (uri: string): void => { this.visit?.register(uri, editable); };
    } else {
      this.authorizePickedUri = authorizePickedUri;
    }
    if (this.visit && mode === 'videoOnly' && maximum === 1) {
      this.minVideoSeconds = Number(parameters.get('minVideoSeconds')) || 0;
      this.maxVideoSeconds = Number(parameters.get('maxVideoSeconds')) || 0;
    }
    const images = mode !== 'videoOnly';
    const videos = mode === 'videoOnly' || mode === 'photoAndVideo';
    const types = photoAccessHelper.PhotoViewMIMETypes;
    this.options.MIMEType = images ? (videos ? types.IMAGE_VIDEO_TYPE : types.IMAGE_TYPE) : types.VIDEO_TYPE;
    const wallAlbum = mode === 'photoOnly' && parameters.get('photoWallAlbum') === true;
    this.albumOptions.filterType = this.options.MIMEType;
    this.albumOptions.themeColorMode = PickerColorMode.DARK;
    this.options.maxSelectNumber = maximum;
    this.options.selectMode = maximum === 1 ? SelectMode.SINGLE_SELECT : SelectMode.MULTI_SELECT;
    if (maximum === 1 && typeof requestId === 'string' && deviceInfo.sdkApiVersion >= 18) {
      this.options.singleSelectionMode = photoAccessHelper.SingleSelectionMode.BROWSER_AND_SELECT_MODE;
    }
    this.options.preselectedUris = uris.slice();
    this.options.isRepeatSelectSupported = false;
    this.options.isPhotoTakingSupported = false;
    const customGrid = parameters.get('usePhotoWallGrid') === true;
    this.options.checkBoxColor = wallAlbum || customGrid ? parameters.get('photoWallAccent') as string : MEDIA_ACCENT;
    if (wallAlbum) {
      this.options.gridMargin = { left: 12, right: 12 };
    } else if (customGrid && deviceInfo.sdkApiVersion >= 14) {
      // The embedded selector owns the item count and multi-select numbers.
      // Reuse the Flutter grid inset without requiring full library access.
      const inset = parameters.get('gridInset');
      if (typeof inset === 'number' && Number.isFinite(inset) && inset >= 0) {
        this.options.gridMargin = { left: inset, right: inset };
      }
    }
    this.options.checkboxTextColor = '#FFFFFFFF';
    this.options.photoBrowserBackgroundColorMode = PickerColorMode.DARK;
    // Older pickers choose their own foreground; keep their matching background.
    if (deviceInfo.sdkApiVersion >= 20) {
      this.options.uiComponentColorMode = wallAlbum ? PickerColorMode.LIGHT : PickerColorMode.DARK;
      this.options.backgroundColor = wallAlbum ? parameters.get('photoWallBackground') as string : '#FF111516';
    }
    if (deviceInfo.sdkApiVersion >= 19) {
      const mimeTypes: string[] = images ? [types.IMAGE_TYPE, types.MOVING_PHOTO_IMAGE_TYPE] : [];
      if (videos) mimeTypes.push(types.VIDEO_TYPE);
      this.options.mimeTypeFilter = { mimeTypeArray: mimeTypes };
      const duration = parameters.get('maxVideoDurationMs') as number;
      const bytes = parameters.get('maxVideoBytes') as number;
      const atMost = photoAccessHelper.FilterOperator.LESS_THAN_OR_EQUAL_TO;
      if (videos && duration > 0) this.options.videoDurationFilter = { filterOperator: atMost, videoDuration: duration };
      if (videos && bytes > 0) {
        const size: photoAccessHelper.FileSizeFilter = { filterOperator: atMost, fileSize: bytes };
        if (!images) this.options.fileSizeFilter = size;
        else if (deviceInfo.sdkApiVersion >= 20) {
          const allImages: photoAccessHelper.FileSizeFilter = {
            filterOperator: photoAccessHelper.FilterOperator.MORE_THAN_OR_EQUAL_TO, fileSize: 0
          };
          this.options.photoViewMimeTypeFileSizeFilters = [
            { photoViewMimeType: types.IMAGE_TYPE, sizeFilter: allImages },
            { photoViewMimeType: types.MOVING_PHOTO_IMAGE_TYPE, sizeFilter: allImages },
            { photoViewMimeType: types.VIDEO_TYPE, sizeFilter: size }
          ];
        }
      }
    }
    if (deviceInfo.sdkApiVersion >= 23) {
      if (wallAlbum || customGrid || typeof requestId === 'string') {
        // The system controls the column count. Request its widest available layout.
        this.options.gridPinchMode = { defaultGridLevel: photoAccessHelper.GridLevel.SPACIOUS };
      }
      this.options.globalMovingPhotoState = parameters.get('allowLivePhoto') === false
        ? photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_DISABLED
        : photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_ENABLED;
    }
    // A system PhotoPickerComponent cannot render into a Flutter texture.
    // Index owns its ordinary ArkUI composition layer; this platform view is
    // retained only for lifetime, layout, and the existing per-view channel.
    AppStorage.setOrCreate(ALBUM_CHOOSER_OWNER, '');
    AppStorage.setOrCreate(PICKER_OVERLAY_VIEWPORT, this.viewport);
    AppStorage.setOrCreate<EmbeddedPhotoPickerView | null>(PICKER_OVERLAY_VIEW, this);
  }

  getView(): WrappedBuilder<[Params]> {
    return new WrappedBuilder(embeddedPhotoPickerBuilder);
  }

  isDisposed(): boolean { return this.disposed; }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.ready = false;
    this.channel.setMethodCallHandler(null);
    if (this.isActiveOverlay()) {
      AppStorage.setOrCreate(ALBUM_CHOOSER_OWNER, '');
      AppStorage.setOrCreate(PICKER_OVERLAY_VIEWPORT, new PhotoPickerViewport());
      AppStorage.setOrCreate<EmbeddedPhotoPickerView | null>(PICKER_OVERLAY_VIEW, null);
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (this.disposed) {
      result.error('picker_closed', '相册已关闭，请重新打开。', null);
      return;
    }
    try {
      switch (call.method) {
        case 'getState':
          result.success(this.state());
          break;
        case 'setViewport':
          this.setViewport(call);
          result.success(null);
          break;
        case 'syncSelection': {
          const count = (call.argument('externalCount') as number) || 0;
          if (!Number.isInteger(count) || count < 0 || count > this.maximum) throw new Error('拍摄照片数量无效。');
          const uris = checkedUris(call.argument('uris') as Object, this.maximum);
          if (uris.length + count > this.maximum) throw new Error('照片总数超过选择上限。');
          // For bounded H5 videos the system callback owns the live selection.
          // A Flutter ready/sync acknowledgement must not overwrite a newer tap.
          if (this.minVideoSeconds > 0 || this.maxVideoSeconds > 0) {
            result.success(null);
            break;
          }
          this.externalCount = count;
          this.uris = uris;
          // This synchronizes checkboxes only. It never grants read access.
          if (this.ready) this.controller.setData(DataType.SET_SELECTED_URIS, this.uris.slice());
          result.success(null);
          break;
        }
        case 'setBrowserMotion': {
          const uri = call.argument('uri') as string;
          const enabled = call.argument('enabled') as boolean;
          if (deviceInfo.sdkApiVersion < 23 || !this.isActiveOverlay() || !this.inPreview || !this.browserMotion ||
              this.options.globalMovingPhotoState === photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_DISABLED ||
              uri !== this.browserUri || typeof enabled !== 'boolean') {
            result.success(false);
            break;
          }
          const state = enabled ? photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_ENABLED
            : photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_DISABLED;
          this.controller.setMovingPhotoState(state).then(() => result.success(true))
            .catch((error: BusinessError) => result.error('motion_preview_failed', error.message, null));
          break;
        }
        case 'authorizeCurrent':
          this.authorizeCurrent(call.argument('uri') as string).then((authorized: boolean) =>
            result.success(authorized)).catch(() => result.success(false));
          break;
        case 'setAlbumChooser': {
          const visible = call.argument('visible') as boolean;
          if (typeof visible !== 'boolean') throw new Error('相册菜单状态无效。');
          this.setAlbumChooser(visible);
          result.success(null);
          break;
        }
        case 'previewSelected':
          if (!this.isActiveOverlay() || !this.ready || !this.uris.length || this.inPreview || this.choosingAlbum()) {
            throw new Error('请先选择需要预览的项目。');
          }
          this.requestedBrowserUri = this.uris[0];
          this.controller.setPhotoBrowserItem(this.uris[0], PhotoBrowserRange.SELECTED_ONLY);
          result.success(null);
          break;
        case 'checkVideoForCompletion': {
          const uri = call.argument('uri') as string;
          this.checkVideoForCompletion(uri).then((message: string | null) => result.success(message))
            .catch(() => result.error('invalid_video', '视频无法读取，请重新选择。', null));
          break;
        }
        case 'exitPreview':
          if (this.ready) this.controller.exitPhotoBrowser();
          result.success(null);
          break;
        case 'replacePreview':
          this.replacePreview(call, result);
          break;
        default:
          result.notImplemented();
      }
    } catch (error) {
      result.error('picker_failed', (error as BusinessError).message || '相册操作失败，请重试。', null);
    }
  }

  controllerReady(): void {
    if (this.disposed) return;
    try {
      this.ready = true;
      this.controller.setPhotoBrowserUIElementVisibility([PhotoBrowserUIElement.BACK_BUTTON], false);
      this.controller.setData(DataType.SET_SELECTED_URIS, this.uris.slice());
      this.channel.invokeMethod('ready', this.state());
      this.emitSelection();
    } catch (error) {
      this.ready = false;
      this.reportError((error as BusinessError).message || '相册加载失败，请重新打开。');
    }
  }

  private choosingAlbum(): boolean {
    return AppStorage.get<string>(ALBUM_CHOOSER_OWNER) === this.overlayOwner;
  }

  private setAlbumChooser(visible: boolean): void {
    if (!this.isActiveOverlay() || !this.ready || this.inPreview) throw new Error('当前无法切换相册。');
    AppStorage.setOrCreate(ALBUM_CHOOSER_OWNER, visible ? this.overlayOwner : '');
    this.channel.invokeMethod('albumChanged', new Map<string, PickerValue>([
      ['albumName', this.albumName], ['choosingAlbum', visible]
    ]));
  }

  albumSelected(album: AlbumInfo): boolean {
    if (this.disposed || !this.choosingAlbum()) return false;
    try {
      this.controller.setData(DataType.SET_ALBUM_URI, album.uri ?? '');
      this.albumName = album.albumName || RECENT_ALBUM;
      this.setAlbumChooser(false);
      return true;
    } catch (error) {
      this.reportError((error as BusinessError).message || '切换相册失败。');
      return false;
    }
  }

  closeAlbumChooser(): void {
    if (this.choosingAlbum()) this.setAlbumChooser(false);
  }

  resetDeletedAlbum(): void {
    if (this.disposed || !this.ready || !this.isActiveOverlay()) return;
    this.controller.setData(DataType.SET_ALBUM_URI, '');
    this.albumName = RECENT_ALBUM;
    this.channel.invokeMethod('albumChanged', new Map<string, PickerValue>([
      ['albumName', this.albumName], ['choosingAlbum', this.choosingAlbum()]
    ]));
  }

  private async readVideoDurationMs(uri: string): Promise<number> {
    const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
    let extractor: media.AVMetadataExtractor | undefined;
    try {
      extractor = await media.createAVMetadataExtractor();
      extractor.fdSrc = { fd: file.fd, offset: 0, length: (await fs.stat(file.fd)).size };
      const info = await extractor.fetchMetadata();
      const duration = Number(info.duration);
      if (!Number.isFinite(duration) || duration <= 0 || !(Number(info.videoWidth) > 0 && Number(info.videoHeight) > 0)) {
        throw new Error('无法读取视频时长。');
      }
      return Math.round(duration);
    } finally {
      try {
        if (extractor) await extractor.release();
      } finally {
        await fs.close(file);
      }
    }
  }

  private externalCount: number = 0;

  private canConfirmCurrent(uri: string): boolean {
    return !this.disposed && this.isActiveOverlay() && this.ready && this.inPreview &&
      uri === this.browserUri && this.uris.length === 0 && this.externalCount === 0;
  }

  private async authorizeCurrent(uri: string): Promise<boolean> {
    if (!this.canConfirmCurrent(uri)) return false;
    checkedUris([uri], 1);
    const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
    try {
      const granted = await helper.requestPhotoUrisReadPermission([uri]);
      if (!granted.includes(uri) || !this.canConfirmCurrent(uri)) return false;
      this.authorizePickedUri(uri);
      return true;
    } finally {
      await helper.release().catch(() => {});
    }
  }

  selected(uri: string): void {
    if (this.disposed) return;
    try {
      checkedUris([uri], 1);
      // Initial selections, browser events and setData do not grant access.
      const isNew = !this.uris.includes(uri);
      if (isNew && this.maximum > 1 && this.uris.length + this.externalCount >= this.maximum) {
        this.controller.setData(DataType.SET_SELECTED_URIS, this.uris.slice());
        this.reportError(`最多选择 ${this.maximum} 张照片。`);
        return;
      }
      if (this.minVideoSeconds > 0 || this.maxVideoSeconds > 0) {
        // Restoring the system checkboxes can echo onSelect for the accepted item.
        if (!this.isActiveOverlay() || !this.visit?.isCurrent()) return;
        if (this.pendingVideo === uri || (!isNew && this.visit?.hasVideoGrant(uri))) return;
        this.pendingVideo = uri;
        const revision = ++this.videoRevision;
        this.emitSelection();
        this.validatePickedVideo(uri, revision).catch((error: Error) => this.reportError(error.message));
        return;
      }
      this.commitSelection(uri);
    } catch (error) {
      this.reportError((error as BusinessError).message || '照片授权失败，请重新选择。');
    }
  }

  private async durationMessage(uri: string): Promise<string | null> {
    try {
      const seconds = Math.round(await this.readVideoDurationMs(uri) / 1000);
      if (this.minVideoSeconds > 0 && seconds < this.minVideoSeconds) return `视频时长不能少于 ${this.minVideoSeconds} 秒，请重新选择。`;
      if (this.maxVideoSeconds > 0 && seconds > this.maxVideoSeconds) return `视频时长不能超过 ${this.maxVideoSeconds} 秒，请重新选择。`;
      return null;
    } catch (_) {
      return '无法读取视频时长，请重新选择。';
    }
  }

  private async validatePickedVideo(uri: string, revision: number): Promise<void> {
    const message = await this.durationMessage(uri);
    if (this.disposed || !this.isActiveOverlay() || revision !== this.videoRevision || !this.visit?.isCurrent()) return;
    this.pendingVideo = null;
    if (message !== null) {
      this.controller.setData(DataType.SET_SELECTED_URIS, this.uris.slice());
      this.emitSelection(message);
      return;
    }
    this.commitSelection(uri);
  }

  private async checkVideoForCompletion(uri: string): Promise<string | null> {
    if (!this.isActiveOverlay() || this.pendingVideo || !this.uris.includes(uri) || !this.visit?.hasVideoGrant(uri)) {
      return '请重新勾选视频。';
    }
    const revision = this.videoRevision;
    const message = await this.durationMessage(uri);
    if (this.disposed || !this.isActiveOverlay() || revision !== this.videoRevision || !this.visit?.hasVideoGrant(uri)) {
      return '请重新勾选视频。';
    }
    if (message !== null) {
      this.visit?.remove(uri);
      this.uris = [];
      this.controller.setData(DataType.SET_SELECTED_URIS, []);
      this.emitSelection(message);
    }
    return message;
  }

  private commitSelection(uri: string): void {
    this.authorizePickedUri(uri);
    if (this.maximum === 1) {
      this.uris = [uri];
      this.externalCount = 0;
    } else if (!this.uris.includes(uri)) {
      this.uris.push(uri);
    }
    // Single-select browsers can omit onPhotoBrowserChanged entirely. The
    // checkbox callback identifies the exact photo the user just selected.
    if (this.inPreview && uri !== this.browserUri) {
      this.browserUri = uri;
      this.browserMotion = false;
      this.emitBrowser();
    }
    this.emitSelection();
  }

  deselected(uri: string): void {
    if (this.disposed) return;
    if (this.pendingVideo === uri) {
      ++this.videoRevision;
      this.pendingVideo = null;
    } else if (this.pendingVideo !== null && this.uris.includes(uri)) {
      // The system may deselect the former single choice while replacing it.
      // Keep its grant until the replacement actually passes validation.
      return;
    } else if (!this.uris.includes(uri)) {
      // onDeselect echoed by SET_SELECTED_URIS after a rejection.
      return;
    }
    this.visit?.remove(uri);
    this.uris = this.uris.filter((item: string) => item !== uri);
    this.emitSelection();
  }

  deleted(items: BaseItemInfo[]): void {
    if (this.disposed) return;
    const deletedUris = items.map((item: BaseItemInfo) => item.uri);
    if (this.pendingVideo && deletedUris.includes(this.pendingVideo)) {
      ++this.videoRevision;
      this.pendingVideo = null;
    }
    for (const uri of deletedUris) {
      if (uri) this.visit?.remove(uri);
    }
    this.uris = this.uris.filter((uri: string) => !deletedUris.includes(uri));
    this.emitSelection();
  }

  enterBrowser(): boolean {
    if (this.disposed) return true;
    // Some picker versions report the first item before the enter event.
    if (!this.inPreview) this.browserUri = this.requestedBrowserUri;
    this.requestedBrowserUri = null;
    this.inPreview = true;
    this.emitBrowser();
    return true;
  }

  exitBrowser(): boolean {
    if (this.disposed) return true;
    this.inPreview = false;
    this.requestedBrowserUri = null;
    this.browserUri = null;
    this.browserMotion = false;
    this.emitBrowser();
    return true;
  }

  browserChanged(item: BaseItemInfo): boolean {
    if (this.disposed) return true;
    this.inPreview = true;
    this.browserUri = item.uri || null;
    this.browserMotion = deviceInfo.sdkApiVersion >= 23 &&
      item.photoSubType === photoAccessHelper.PhotoSubtype.MOVING_PHOTO;
    this.emitBrowser();
    return true;
  }

  browserChangeStartCallback(): PhotoBrowserChangeStartCallback | undefined {
    if (deviceInfo.sdkApiVersion < 23) return undefined;
    return (item: BaseItemInfo): void => {
      if (this.inPreview && this.browserUri !== item.uri) this.browserChanged(item);
    };
  }

  errorCallback(): ErrorCallback | undefined {
    if (deviceInfo.sdkApiVersion < 23) return undefined;
    return (error: PickerError): void => {
      this.reportError(error.message || '系统相册操作失败，请重试。');
    };
  }

  private state(): Map<string, PickerValue> {
    return new Map<string, PickerValue>([
      ['uris', this.uris.slice()], ['checkingVideo', this.pendingVideo !== null], ['inPreview', this.inPreview],
      ['uri', this.browserUri], ['browserMotion', this.browserMotion], ['ready', this.ready],
      ['albumName', this.albumName], ['choosingAlbum', this.choosingAlbum()],
      ['viewportVisible', this.isActiveOverlay() && this.viewport.visible &&
        (AppStorage.get<boolean>(PICKER_PAGE_VISIBLE) ?? true)],
      ['pageVisible', AppStorage.get<boolean>(PICKER_PAGE_VISIBLE) ?? true],
      ['viewportLeft', this.viewport.left], ['viewportTop', this.viewport.top],
      ['viewportWidth', this.viewport.width], ['viewportHeight', this.viewport.height]
    ]);
  }

  private isActiveOverlay(): boolean {
    return AppStorage.get<EmbeddedPhotoPickerView | null>(PICKER_OVERLAY_VIEW)?.overlayOwner === this.overlayOwner;
  }

  private setViewport(call: MethodCall): void {
    if (!this.isActiveOverlay()) throw new Error('此相册已被新的选图页面替换。');
    const left = call.argument('left') as number;
    const top = call.argument('top') as number;
    const width = call.argument('width') as number;
    const height = call.argument('height') as number;
    const visible = call.argument('visible') as boolean;
    if (typeof left !== 'number' || typeof top !== 'number' ||
      typeof width !== 'number' || typeof height !== 'number' ||
      !Number.isFinite(left) || !Number.isFinite(top) ||
      !Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0 ||
      typeof visible !== 'boolean') {
      throw new Error('相册显示区域无效。');
    }
    const interactive = call.argument('interactive') !== false;
    this.viewport = new PhotoPickerViewport(left, top, width, height, visible, interactive);
    const cardScrim = call.argument('cardScrim') as string | null;
    if (typeof cardScrim === 'string') this.viewport.cardScrim = cardScrim;
    this.viewport.setCard(call.argument('cardLeft') as number, call.argument('cardTop') as number,
      call.argument('cardWidth') as number, call.argument('cardHeight') as number,
      call.argument('cardRadius') as number);
    AppStorage.setOrCreate(PICKER_OVERLAY_VIEWPORT, this.viewport);
  }

  private emitSelection(message: string = ''): void {
    this.channel.invokeMethod('selectionChanged', new Map<string, PickerValue>([
      ['uris', this.uris.slice()], ['checkingVideo', this.pendingVideo !== null], ['message', message]
    ]));
  }

  private emitBrowser(): void {
    this.channel.invokeMethod('browserChanged', new Map<string, PickerValue>([
      ['inPreview', this.inPreview], ['uri', this.browserUri], ['browserMotion', this.browserMotion]
    ]));
  }

  private reportError(message: string): void {
    if (!this.disposed) this.channel.invokeMethod('error', new Map<string, PickerValue>([['message', message]]));
  }

  private replacePreview(call: MethodCall, result: MethodResult): void {
    if (!this.ready) throw new Error('相册尚未就绪，请稍后重试。');
    const originalUri = call.argument('assetId') as string;
    checkedUris([originalUri], 1);
    if (!this.uris.includes(originalUri)) throw new Error('请先勾选照片，再更新编辑预览。');
    const path = call.argument('path') as string | null;
    let replacementUri = originalUri;
    if (path !== null && path !== undefined) {
      const root = `${this.context.filesDir}/exports`;
      if (typeof path !== 'string' || !path.startsWith(`${root}/`)) throw new Error('编辑副本必须位于应用的编辑目录。');
      const parts = path.substring(root.length + 1).split('/');
      const managed = parts.length === 4 && parts[0] === '.photo_kit_drafts' && /^session_[a-zA-Z0-9_-]+$/.test(parts[1]);
      const legacy = parts.length === 3 && parts[0] === '.edits';
      if ((!managed && !legacy) || !/^photo_edit_[a-zA-Z0-9_-]+$/.test(parts[parts.length - 2]) ||
        parts[parts.length - 1] !== 'edited.png') throw new Error('编辑副本路径无效。');
      let directory = root;
      for (let i = 0; i < parts.length; i++) {
        if (!fs.lstatSync(directory).isDirectory()) throw new Error('编辑目录无效。');
        directory += `/${parts[i]}`;
      }
      if (managed && !isOwnedDraftSession(`${root}/${parts[0]}/${parts[1]}`)) throw new Error('编辑草稿归属无效。');
      const info = fs.lstatSync(path);
      if (!info.isFile() || info.size <= 0) throw new Error('编辑副本不存在或不可读取。');
      replacementUri = fileUri.getUriFromPath(path);
    }
    // Only replace picker presentation. Never save an asset or alter the original.
    this.controller.replacePhotoPickerPreview(originalUri, replacementUri, (error: BusinessError) => {
      if (error) result.error('picker_preview_failed', error.message || '编辑结果预览更新失败。', null);
      else result.success(null);
    });
  }
}

@Builder
function embeddedPhotoPickerBuilder(_params: Params) {
  // The actual system picker is composed above FlutterPage in Index.ets.
  Column() {}.width('100%').height('100%')
}

@Component
export struct EmbeddedPhotoPickerOverlay {
  @StorageLink('livePhotoPickerOverlayView') private activeView: EmbeddedPhotoPickerView | null = null;
  @StorageLink('livePhotoPickerOverlayViewport') private viewport: PhotoPickerViewport = new PhotoPickerViewport();
  @StorageLink('livePhotoPickerPageVisible') private pageVisible: boolean = true;

  build() {
    Stack() {
      // A new owner must create a fresh system component. Merely hiding the
      // current owner leaves its controller, selection, and scroll state alive.
      ForEach(this.activeView ? [this.activeView] : [], (view: EmbeddedPhotoPickerView) => {
        EmbeddedPhotoPicker({ view: view })
      }, (view: EmbeddedPhotoPickerView) => view.overlayOwner)
      if (this.viewport.cardCutout.length > 0) {
        // Match Flutter's modal barrier on the surrounding app chrome.
        Blank().width('100%').height('100%').backgroundColor(this.viewport.cardScrim)
      }
    }
    .width(px2vp(this.viewport.width))
    .height(px2vp(this.viewport.height))
    .position({ x: px2vp(this.viewport.left), y: px2vp(this.viewport.top) })
    .visibility(this.activeView && this.viewport.visible && this.pageVisible ? Visibility.Visible : Visibility.Hidden)
    // None alone still lets the system PhotoPicker's children claim taps.
    .enabled(this.viewport.interactive || deviceInfo.sdkApiVersion >= 20)
    .hitTestBehavior(this.viewport.interactive ? HitTestMode.Default :
      (deviceInfo.sdkApiVersion >= 20 ? HitTestMode.BLOCK_DESCENDANTS : HitTestMode.None))
    .accessibilityLevel(this.viewport.cardCutout.length > 0 ? 'no-hide-descendants' : 'auto')
    .clipShape(new PathShape({ commands: this.viewport.cardCutout ||
      `M 0 0 H ${this.viewport.width} V ${this.viewport.height} H 0 Z` }))
  }
}

@Component
struct EmbeddedPhotoPicker {
  view: EmbeddedPhotoPickerView | null = null;
  @StorageLink('livePhotoAlbumChooserOwner') private chooserOwner: string = '';

  build() {
    if (this.view) {
      Stack() {
        PhotoPickerComponent({
          pickerOptions: this.view.options,
          pickerController: this.view.controller,
          onSelect: (uri: string) => this.view!.selected(uri),
          onDeselect: (uri: string) => this.view!.deselected(uri),
          onPickerControllerReady: () => this.view!.controllerReady(),
          onEnterPhotoBrowser: () => this.view!.enterBrowser(),
          onExitPhotoBrowser: () => this.view!.exitBrowser(),
          onPhotoBrowserChangeStart: this.view.browserChangeStartCallback(),
          onPhotoBrowserChanged: (item: BaseItemInfo) => this.view!.browserChanged(item),
          onSelectedItemsDeleted: (items: BaseItemInfo[]) => this.view!.deleted(items),
          onCurrentAlbumDeleted: () => this.view!.resetDeletedAlbum(),
          onError: this.view.errorCallback()
        }).width('100%').height('100%')
          .visibility(this.chooserOwner === this.view.overlayOwner ? Visibility.Hidden : Visibility.Visible)
        if (this.chooserOwner === this.view.overlayOwner) {
          AlbumPickerComponent({
            albumPickerOptions: this.view.albumOptions,
            onAlbumClick: (album: AlbumInfo) => this.view!.albumSelected(album),
            onEmptyAreaClick: () => this.view!.closeAlbumChooser()
          }).width('100%').height('100%')
        }
      }.width('100%').height('100%')
    }
  }
}
