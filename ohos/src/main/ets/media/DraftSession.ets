import { BusinessError } from '@ohos.base';
import fs from '@ohos.file.fs';

class DraftOwner {
  owner: string = '';
  schemaVersion: number = 0;
}

// The Dart store writes a small ownership marker into every managed session.
export function isOwnedDraftSession(session: string): boolean {
  const path = `${session}/.owner.json`;
  try {
    const info = fs.lstatSync(path);
    if (!info.isFile() || info.isSymbolicLink() || info.size > 4096) return false;
    const marker = JSON.parse(fs.readTextSync(path)) as DraftOwner;
    return marker.owner === 'live_photo_kit' && marker.schemaVersion === 1;
  } catch (_) { return false; }
}

// A new local delivery either uses the capture directly or comes from a
// private photo_edit_* job beneath the same Dart-owned session.
export function validateDeliveryPath(path: string, roots: string[], video: boolean, existing: boolean): void {
  const invalid = (): Error => new Error('媒体必须位于当前应用的有效草稿目录中。');
  if (typeof path !== 'string' || typeof video !== 'boolean' || path.includes('\\') || path.includes('\u0000') ||
    !(video ? path.endsWith('.mp4') : path.endsWith('.jpg') || (existing && path.endsWith('.png')))) throw invalid();
  const root = roots.find((base: string) => path.startsWith(`${base}/`));
  if (!root) throw invalid();
  const parts = path.slice(root.length + 1).split('/');
  const index = parts.lastIndexOf('.photo_kit_drafts');
  if (parts.some((part: string) => !part || part === '.' || part === '..') ||
    index < 0 || !parts[index + 1]?.startsWith('session_') ||
    !(parts.length === index + 3 || (parts.length === index + 4 && parts[index + 2].startsWith('photo_edit_')))) {
    throw invalid();
  }
  let current = root;
  for (let i = 0; i < parts.length - 1; i++) {
    current += `/${parts[i]}`;
    const info = fs.lstatSync(current);
    if (info.isSymbolicLink() || !info.isDirectory() || (i === index + 1 && !isOwnedDraftSession(current))) throw invalid();
  }
  if (existing) {
    const file = fs.lstatSync(path);
    if (!file.isFile() || file.isSymbolicLink() || !file.size) throw invalid();
  } else {
    // access() would miss a dangling link.
    try { fs.lstatSync(path); } catch (error) {
      if ((error as BusinessError).code === 13900002 || (error as Error).message.includes('ENOENT')) return;
      throw invalid();
    }
    throw invalid();
  }
}
