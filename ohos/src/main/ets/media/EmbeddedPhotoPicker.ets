import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import deviceInfo from '@ohos.deviceInfo';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import {
  BaseItemInfo, DataType, ErrorCallback, PhotoPickerComponent, PickerController,
  PickerError, PickerOptions, PickerColorMode, PhotoBrowserUIElement, SelectMode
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
let nextOverlayOwner: number = 0;

class PhotoPickerViewport {
  left: number = 0;
  top: number = 0;
  width: number = 1;
  height: number = 1;
  visible: boolean = false;

  constructor(left: number = 0, top: number = 0, width: number = 1, height: number = 1,
    visible: boolean = false) {
    this.left = left;
    this.top = top;
    this.width = width;
    this.height = height;
    this.visible = visible;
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
  private context: common.UIAbilityContext;
  private visit?: PhotoSourceSession;
  private channel: MethodChannel;
  private maximum: number;
  private uris: string[];
  private inPreview: boolean = false;
  private browserUri: string | null = null;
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
    const images = mode !== 'videoOnly';
    const videos = mode === 'videoOnly' || mode === 'photoAndVideo';
    const types = photoAccessHelper.PhotoViewMIMETypes;
    this.options.MIMEType = images ? (videos ? types.IMAGE_VIDEO_TYPE : types.IMAGE_TYPE) : types.VIDEO_TYPE;
    this.options.maxSelectNumber = maximum;
    this.options.selectMode = maximum === 1 ? SelectMode.SINGLE_SELECT : SelectMode.MULTI_SELECT;
    this.options.preselectedUris = uris.slice();
    this.options.isRepeatSelectSupported = false;
    this.options.isPhotoTakingSupported = false;
    this.options.checkBoxColor = MEDIA_ACCENT;
    this.options.checkboxTextColor = '#FFFFFFFF';
    this.options.photoBrowserBackgroundColorMode = PickerColorMode.DARK;
    // Older pickers choose their own foreground; keep their matching background.
    if (deviceInfo.sdkApiVersion >= 20) {
      this.options.uiComponentColorMode = PickerColorMode.DARK;
      this.options.backgroundColor = '#FF111516';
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
      this.options.globalMovingPhotoState = photoAccessHelper.MovingPhotoBadgeStateType.MOVING_PHOTO_ENABLED;
    }
    // A system PhotoPickerComponent cannot render into a Flutter texture.
    // Index owns its ordinary ArkUI composition layer; this platform view is
    // retained only for lifetime, layout, and the existing per-view channel.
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
          this.externalCount = count;
          this.uris = uris;
          // This synchronizes checkboxes only. It never grants read access.
          if (this.ready) this.controller.setData(DataType.SET_SELECTED_URIS, this.uris.slice());
          result.success(null);
          break;
        }
        case 'authorizeCurrent':
          this.authorizeCurrent(call.argument('uri') as string).then((authorized: boolean) =>
            result.success(authorized)).catch(() => result.success(false));
          break;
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
      this.authorizePickedUri(uri);
      if (this.maximum === 1) {
        this.uris = [uri];
        this.externalCount = 0;
      } else if (isNew) {
        this.uris.push(uri);
      }
      this.emitSelection();
    } catch (error) {
      this.reportError((error as BusinessError).message || '照片授权失败，请重新选择。');
    }
  }

  deselected(uri: string): void {
    if (this.disposed) return;
    this.visit?.remove(uri);
    this.uris = this.uris.filter((item: string) => item !== uri);
    this.emitSelection();
  }

  deleted(items: BaseItemInfo[]): void {
    if (this.disposed) return;
    const deletedUris = items.map((item: BaseItemInfo) => item.uri);
    for (const uri of deletedUris) {
      if (uri) this.visit?.remove(uri);
    }
    this.uris = this.uris.filter((uri: string) => !deletedUris.includes(uri));
    this.emitSelection();
  }

  enterBrowser(): boolean {
    if (this.disposed) return true;
    // Some picker versions report the first item before the enter event.
    if (!this.inPreview) this.browserUri = null;
    this.inPreview = true;
    this.emitBrowser();
    return true;
  }

  exitBrowser(): boolean {
    if (this.disposed) return true;
    this.inPreview = false;
    this.browserUri = null;
    this.emitBrowser();
    return true;
  }

  browserChanged(item: BaseItemInfo): boolean {
    if (this.disposed) return true;
    this.inPreview = true;
    this.browserUri = item.uri || null;
    this.emitBrowser();
    return true;
  }

  errorCallback(): ErrorCallback | undefined {
    if (deviceInfo.sdkApiVersion < 23) return undefined;
    return (error: PickerError): void => {
      this.reportError(error.message || '系统相册操作失败，请重试。');
    };
  }

  private state(): Map<string, PickerValue> {
    return new Map<string, PickerValue>([
      ['uris', this.uris.slice()], ['inPreview', this.inPreview],
      ['uri', this.browserUri], ['ready', this.ready],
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
    this.viewport = new PhotoPickerViewport(left, top, width, height, visible);
    AppStorage.setOrCreate(PICKER_OVERLAY_VIEWPORT, this.viewport);
  }

  private emitSelection(): void {
    this.channel.invokeMethod('selectionChanged', new Map<string, PickerValue>([['uris', this.uris.slice()]]));
  }

  private emitBrowser(): void {
    this.channel.invokeMethod('browserChanged', new Map<string, PickerValue>([
      ['inPreview', this.inPreview], ['uri', this.browserUri]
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
    Column() {
      // A new owner must create a fresh system component. Merely hiding the
      // current owner leaves its controller, selection, and scroll state alive.
      ForEach(this.activeView ? [this.activeView] : [], (view: EmbeddedPhotoPickerView) => {
        EmbeddedPhotoPicker({ view: view })
      }, (view: EmbeddedPhotoPickerView) => view.overlayOwner)
    }
    .width(px2vp(this.viewport.width))
    .height(px2vp(this.viewport.height))
    .position({ x: px2vp(this.viewport.left), y: px2vp(this.viewport.top) })
    .visibility(this.activeView && this.viewport.visible && this.pageVisible ? Visibility.Visible : Visibility.Hidden)
    .clip(true)
  }
}

@Component
struct EmbeddedPhotoPicker {
  view: EmbeddedPhotoPickerView | null = null;

  build() {
    if (this.view) {
      PhotoPickerComponent({
        pickerOptions: this.view.options,
        pickerController: this.view.controller,
        onSelect: (uri: string) => this.view!.selected(uri),
        onDeselect: (uri: string) => this.view!.deselected(uri),
        onPickerControllerReady: () => this.view!.controllerReady(),
        onEnterPhotoBrowser: () => this.view!.enterBrowser(),
        onExitPhotoBrowser: () => this.view!.exitBrowser(),
        onPhotoBrowserChanged: (item: BaseItemInfo) => this.view!.browserChanged(item),
        onSelectedItemsDeleted: (items: BaseItemInfo[]) => this.view!.deleted(items),
        onError: this.view.errorCallback()
      }).width('100%').height('100%')
    }
  }
}
