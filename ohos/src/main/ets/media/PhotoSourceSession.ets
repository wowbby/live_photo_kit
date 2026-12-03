// Grants for a native host which consumes the component's selected Photos resources itself.
// Keep only references from this visit. No asset is opened or prepared to record a selection.
export class PhotoSourceSession {
  private static current?: PhotoSourceSession;
  private readonly id: string;
  private readonly source: string;
  private readonly mode: string;
  private readonly count: number;
  private selected: Set<string> = new Set<string>();
  private editableUris: Set<string> = new Set<string>();
  private captureId: string = '';
  private captureUri: string = '';
  onEnd?: () => void;

  isCurrent(): boolean { return PhotoSourceSession.current === this; }

  private constructor(id: string, source: string, mode: string, count: number) {
    this.id = id;
    this.source = source;
    this.mode = mode;
    this.count = count;
  }

  static begin(id: string, source: string, media: string, count: number): void {
    if (PhotoSourceSession.current || !id || (source !== 'album' && source !== 'camera') ||
      (media !== 'image' && media !== 'video') || !Number.isInteger(count) || count < 1 || count > (source === 'album' ? 500 : 1)) {
      throw new Error('媒体选择会话无效。');
    }
    PhotoSourceSession.current = new PhotoSourceSession(id, source, media === 'video' ? 'videoOnly' : 'photoOnly', count);
  }

  static end(id: string): void {
    const visit = PhotoSourceSession.current;
    if (visit && visit.id === id) {
      PhotoSourceSession.current = undefined;
      visit.onEnd?.();
      visit.onEnd = undefined;
    }
  }

  static album(id: string, mode: string, count: number): PhotoSourceSession | undefined {
    const visit = PhotoSourceSession.current;
    if (visit && visit.source === 'album' && id === visit.id && mode === visit.mode && count === visit.count) {
      return visit;
    }
    return undefined;
  }

  static camera(mode: string): PhotoSourceSession | undefined {
    const visit = PhotoSourceSession.current;
    if (visit && visit.source === 'camera' && mode === visit.mode) {
      return visit;
    }
    return undefined;
  }

  register(uri: string, editable: boolean = false): void {
    if (PhotoSourceSession.current !== this || !uri.startsWith('file://media/Photo/')) return;
    if (this.count === 1) { this.selected.clear(); this.editableUris.clear(); }
    this.selected.add(uri);
    if (editable) this.editableUris.add(uri);
  }

  remove(uri: string): void { this.selected.delete(uri); this.editableUris.delete(uri); }

  hasVideoGrant(uri: string): boolean {
    return this.isCurrent() && this.source === 'album' && this.mode === 'videoOnly' && this.selected.has(uri);
  }

  static allowsEditing(uri: string): boolean {
    return PhotoSourceSession.current?.editableUris.has(uri) ?? false;
  }

  static acceptsAlbum(id: string, uris: string[]): boolean {
    const visit = PhotoSourceSession.current;
    return visit !== undefined && visit.source === 'album' && id === visit.id && uris.length > 0 &&
      uris.length <= visit.count && new Set<string>(uris).size === uris.length &&
      uris.every((uri: string): boolean => visit.selected.has(uri));
  }

  saved(path: string, uri: string): void {
    if (PhotoSourceSession.current !== this || !uri.startsWith('file://media/Photo/')) return;
    const name = path.slice(path.lastIndexOf('/') + 1);
    if (!/^capture-[0-9]+-[0-9]+\.(jpg|mp4)$/.test(name)) return;
    this.captureId = name.slice(0, name.lastIndexOf('.'));
    this.captureUri = uri;
  }

  static savedCapture(id: string, captureId: string): string | undefined {
    const visit = PhotoSourceSession.current;
    if (visit && visit.source === 'camera' && visit.id === id && captureId && visit.captureId === captureId) {
      return visit.captureUri;
    }
    return undefined;
  }
}
