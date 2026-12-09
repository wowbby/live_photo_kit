import common from '@ohos.app.ability.common';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';
import bundleManager from '@ohos.bundle.bundleManager';
import deviceInfo from '@ohos.deviceInfo';
import photo from '@ohos.file.photoAccessHelper';
import dataSharePredicates from '@ohos.data.dataSharePredicates';
import image from '@ohos.multimedia.image';

const READ_PHOTOS = 'ohos.permission.READ_IMAGEVIDEO';

class WallAlbumAccessError extends Error {
  readonly code: number = 201;
  constructor() { super('照片读取授权已变更，请重新选择。'); }
}

export async function wallAlbumPermission(context: common.UIAbilityContext, request: boolean): Promise<boolean> {
  try {
    const manager = abilityAccessCtrl.createAtManager();
    const granted = (): boolean => manager.checkAccessTokenSync(context.applicationInfo.accessTokenId, READ_PHOTOS)
      === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    if (granted()) return true;
    if (!request) return false;
    const bundle = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_REQUESTED_PERMISSION);
    if (!bundle.reqPermissionDetails.some((item: bundleManager.ReqPermissionDetail): boolean => item.name === READ_PHOTOS)) {
      return false;
    }
    await manager.requestPermissionsFromUser(context, [READ_PHOTOS]);
    return granted();
  } catch (_) {
    return false;
  }
}

class WallAlbumCursor {
  id: string;
  library: photo.PhotoAccessHelper;
  rows: photo.FetchResult<photo.PhotoAsset>;

  constructor(id: string, library: photo.PhotoAccessHelper, rows: photo.FetchResult<photo.PhotoAsset>) {
    this.id = id;
    this.library = library;
    this.rows = rows;
  }
}

export class PhotoWallLibrary {
  private context: common.UIAbilityContext;
  private cursor?: WallAlbumCursor;
  private pages: Promise<void> = Promise.resolve();
  private albumTypes: Map<string, photo.AlbumType> = new Map<string, photo.AlbumType>();

  constructor(context: common.UIAbilityContext) { this.context = context; }

  private async open(): Promise<photo.PhotoAccessHelper> {
    if (!await wallAlbumPermission(this.context, false)) throw new WallAlbumAccessError();
    return photo.getPhotoAccessHelper(this.context);
  }

  async albums(): Promise<Map<string, string>[]> {
    const library = await this.open();
    const rows: Map<string, string>[] = [];
    const types: Map<string, photo.AlbumType> = new Map<string, photo.AlbumType>();
    const sources = [photo.AlbumType.USER, photo.AlbumType.SYSTEM];
    if (deviceInfo.sdkApiVersion >= 23) sources.push(photo.AlbumType.SOURCE);
    try {
      for (const type of sources) {
        const albums = await library.getAlbums(type,
          type === photo.AlbumType.SYSTEM ? photo.AlbumSubtype.FAVORITE : photo.AlbumSubtype.ANY);
        try {
          if (albums.getCount() === 0) continue;
          for (const album of await albums.getAllObjects()) {
            if (album.count === 0 || album.imageCount === 0 || types.has(album.albumUri)) continue;
            types.set(album.albumUri, type);
            rows.push(new Map<string, string>([['id', album.albumUri], ['name', album.albumName]]));
          }
        } finally { albums.close(); }
      }
      this.albumTypes = types;
      return rows;
    } finally { await library.release(); }
  }

  page(albumId: string, offset: number, limit: number): Promise<Map<string, string | boolean>[]> {
    // Queue tab switches and scroll reads so a result is never closed while it is in use.
    const read = this.pages.then(() => this.readPage(albumId, offset, limit));
    this.pages = read.then((): void => {}, (): void => {});
    return read;
  }

  close(): Promise<void> {
    const closed = this.pages.then(() => this.closeCursor());
    this.pages = closed.catch((): void => {});
    return closed;
  }

  private async closeCursor(): Promise<void> {
    const cursor = this.cursor;
    this.cursor = undefined;
    if (!cursor) return;
    try { cursor.rows.close(); }
    finally { await cursor.library.release(); }
  }

  private async openCursor(albumId: string): Promise<WallAlbumCursor> {
    const library = await this.open();
    try {
      const where = new dataSharePredicates.DataSharePredicates();
      where.equalTo(photo.PhotoKeys.PHOTO_TYPE, photo.PhotoType.IMAGE)
        .orderByDesc(photo.PhotoKeys.DATE_ADDED).orderByDesc(photo.PhotoKeys.DATE_TAKEN)
        .orderByDesc(photo.PhotoKeys.DISPLAY_NAME);
      const options: photo.FetchOptions = { predicates: where, fetchColumns: [photo.PhotoKeys.PHOTO_SUBTYPE] };
      if (albumId.length === 0) return new WallAlbumCursor(albumId, library, await library.getAssets(options));
      const type = this.albumTypes.get(albumId);
      if (type === undefined) throw new Error('相册已失效，请重新打开相册列表。');
      const match = new dataSharePredicates.DataSharePredicates();
      match.equalTo(photo.AlbumKeys.URI, albumId);
      const albums = await library.getAlbums(type, photo.AlbumSubtype.ANY, { predicates: match, fetchColumns: [] });
      try {
        if (albums.getCount() === 0) throw new Error('相册已移除。');
        const album = await albums.getFirstObject();
        return new WallAlbumCursor(albumId, library, await album.getAssets(options));
      } finally { albums.close(); }
    } catch (error) {
      await library.release();
      throw error as Error;
    }
  }

  private async readPage(albumId: string, offset: number, limit: number): Promise<Map<string, string | boolean>[]> {
    if (typeof albumId !== 'string' || !Number.isInteger(offset) || offset < 0 ||
      !Number.isInteger(limit) || limit < 1 || limit > 256) throw new Error('相册分页参数无效。');
    try {
      if (!this.cursor || offset === 0 || this.cursor.id !== albumId) {
        await this.closeCursor();
        this.cursor = await this.openCursor(albumId);
      } else if (!await wallAlbumPermission(this.context, false)) {
        throw new WallAlbumAccessError();
      }
      const rows = this.cursor.rows;
      const total = rows.getCount();
      const count = Math.min(limit, total - offset);
      let assets: photo.PhotoAsset[] = [];
      if (count > 0 && deviceInfo.sdkApiVersion >= 23) {
        assets = await rows.getRangeObjects(offset, count);
      } else {
        for (let i = 0; i < count; i++) assets.push(await rows.getObjectByPosition(offset + i));
      }
      const page = assets.map((asset: photo.PhotoAsset): Map<string, string | boolean> =>
        new Map<string, string | boolean>([['id', asset.uri],
          ['moving', asset.get(photo.PhotoKeys.PHOTO_SUBTYPE) === photo.PhotoSubtype.MOVING_PHOTO]]));
      if (count < limit) await this.closeCursor();
      return page;
    } catch (error) {
      await this.closeCursor();
      throw error as Error;
    }
  }

  private async imageAsset(library: photo.PhotoAccessHelper, id: string): Promise<photo.PhotoAsset | null> {
    if (typeof id !== 'string' || !id.startsWith('file://media/Photo/')) throw new Error('无效的相册图片。');
    const where = new dataSharePredicates.DataSharePredicates();
    where.equalTo(photo.PhotoKeys.URI, id);
    const rows = await library.getAssets({ predicates: where, fetchColumns: [] });
    try {
      if (rows.getCount() === 0) return null;
      const asset = await rows.getFirstObject();
      return asset.photoType === photo.PhotoType.IMAGE ? asset : null;
    } finally { rows.close(); }
  }

  async isReadable(id: string): Promise<boolean> {
    const library = await this.open();
    try { return await this.imageAsset(library, id) !== null; }
    finally { await library.release(); }
  }

  async thumbnail(id: string, size: number): Promise<Uint8Array> {
    if (!Number.isInteger(size) || size < 1 || size > 512) throw new Error('缩略图尺寸无效。');
    const library = await this.open();
    try {
      const asset = await this.imageAsset(library, id);
      if (asset === null) throw new Error('图片已移除。');
      const pixels = await asset.getThumbnail({ width: size, height: size });
      try {
        const packer = image.createImagePacker();
        try { return new Uint8Array(await packer.packToData(pixels, { format: 'image/jpeg', quality: 86 })); }
        finally { await packer.release(); }
      } finally { await pixels.release(); }
    } finally { await library.release(); }
  }
}
