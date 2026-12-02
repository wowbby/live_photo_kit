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
