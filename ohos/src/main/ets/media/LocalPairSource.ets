import fs from '@ohos.file.fs';
import cryptoFramework from '@ohos.security.cryptoFramework';

export class LocalImportError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; }
}

export class LocalPairSource {
  path: string;
  info: fs.Stat;
  private ancestors: string[] = [];
  private identities: fs.Stat[] = [];
  private expectedHash?: string;

  static validateExpectations(hash?: string, bytes?: number): void {
    if (hash !== undefined && hash !== null && (typeof hash !== 'string' || !/^[a-fA-F0-9]{64}$/.test(hash))) {
      throw new LocalImportError('invalid_argument', '预期 SHA-256 无效。');
    }
    if (bytes !== undefined && bytes !== null && (typeof bytes !== 'number' || !Number.isSafeInteger(bytes) || bytes <= 0)) {
      throw new LocalImportError('invalid_argument', '预期文件大小无效。');
    }
  }

  constructor(path: string, roots: string[], hash?: string, bytes?: number) {
    LocalPairSource.validateExpectations(hash, bytes);
    if (typeof path !== 'string' || !path.startsWith('/') || path.includes('\\') || path.includes('\u0000') ||
      path.substring(1).split('/').some((part: string) => !part || part === '.' || part === '..')) {
      throw new LocalImportError('invalid_argument', '导入路径无效。');
    }
    this.expectedHash = hash ? hash.toLowerCase() : undefined;
    this.path = '';
    // Canonicalize only trusted OS-provided roots. Descendant links are never
    // accepted, including links whose targets remain within the sandbox.
    for (const root of roots) {
      const directory = fs.openSync(root, fs.OpenMode.READ_ONLY);
      try {
        const canonical = directory.path;
        const prefix = path.startsWith(`${root}/`) ? root : canonical;
        if (!path.startsWith(`${prefix}/`)) continue;
        this.path = canonical + path.substring(prefix.length);
        this.ancestors.push(canonical);
        this.identities.push(fs.statSync(directory.fd));
        break;
      } finally { fs.closeSync(directory); }
    }
    if (!this.path) throw new LocalImportError('invalid_argument', '导入文件必须位于应用 files/cache 目录。');
    try {
      let current = this.ancestors[0];
      const parts = this.path.substring(current.length + 1).split('/');
      for (let i = 0; i < parts.length; i++) {
        current += `/${parts[i]}`;
        const info = fs.lstatSync(current);
        if (info.isSymbolicLink() || (i < parts.length - 1 ? !info.isDirectory() : !info.isFile())) {
          throw new LocalImportError('invalid_argument', '导入路径不能包含链接或非普通文件。');
        }
        this.ancestors.push(current);
        this.identities.push(info);
      }
      this.info = this.identities[this.identities.length - 1];
      if (this.info.size <= 0 || (bytes !== undefined && bytes !== null && bytes !== this.info.size)) throw this.changed();
    } catch (error) {
      if (error instanceof LocalImportError) throw error;
      throw this.changed();
    }
  }

  private changed(): LocalImportError { return new LocalImportError('source_changed', '导入源文件缺失或已发生变化。'); }

  private sameFile(info: fs.Stat): boolean {
    return info.isFile() && info.ino === this.info.ino && info.size === this.info.size &&
      info.mtime === this.info.mtime && info.ctime === this.info.ctime &&
      info.mtimeNs === this.info.mtimeNs && info.ctimeNs === this.info.ctimeNs;
  }

  private revalidate(): void {
    try {
      for (let i = 0; i < this.ancestors.length; i++) {
        const now = fs.lstatSync(this.ancestors[i]);
        if (now.isSymbolicLink() || now.ino !== this.identities[i].ino ||
          (i === this.ancestors.length - 1 ? !this.sameFile(now) : !now.isDirectory())) throw this.changed();
      }
    } catch (_) { throw this.changed(); }
  }

  async copyTo(destination: string): Promise<void> {
    this.revalidate();
    let source: fs.File;
    try { source = fs.openSync(this.path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW); }
    catch (_) { throw this.changed(); }
    try {
      // The SDK has no openat or stat.dev. Checking the pinned inode and the
      // entire ancestor chain immediately after open detects ordinary swaps.
      // This cannot make pathname traversal atomic against a hostile writer
      // that swaps and restores parent directories between these checks.
      this.revalidate();
      if (!this.sameFile(fs.statSync(source.fd)) || source.path !== this.path) throw this.changed();
      const target = await fs.open(destination, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.NOFOLLOW);
      try {
        const hash = cryptoFramework.createMd('SHA256');
        const buffer = new ArrayBuffer(64 * 1024);
        let copied = 0;
        while (true) {
          let count: number;
          try { count = await fs.read(source.fd, buffer); } catch (_) { throw this.changed(); }
          if (count === 0) break;
          if (count < 0 || copied + count > this.info.size) throw this.changed();
          const chunk = buffer.slice(0, count);
          await hash.update({ data: new Uint8Array(chunk) });
          let written = 0;
          while (written < count) {
            const size = await fs.write(target.fd, chunk.slice(written));
            if (size <= 0) throw new Error('导入缓存写入失败。');
            written += size;
          }
          copied += count;
        }
        const digest = await hash.digest();
        let hex = '';
        for (const byte of digest.data) hex += byte.toString(16).padStart(2, '0');
        if (copied !== this.info.size || (this.expectedHash !== undefined && hex !== this.expectedHash) ||
          !this.sameFile(fs.statSync(source.fd)) || fs.statSync(target.fd).size !== copied) throw this.changed();
        this.revalidate();
      } finally { await fs.close(target); }
    } finally { fs.closeSync(source); }
  }
}
