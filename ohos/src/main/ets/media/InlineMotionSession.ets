import { MethodResult } from '@ohos/flutter_ohos';

/** One pending play per view; only positive media progress proves playback. */
export class InlineMotionSession {
  private pending?: MethodResult;
  private ready: boolean = false;
  private running: boolean = false;
  private played: boolean = false;
  private revealed: boolean = false;
  private closed: boolean = false;
  private broken: boolean = false;
  private restart: () => void;
  private pause: () => void;
  private reveal: () => void;

  constructor(restart: () => void, pause: () => void, reveal: () => void) {
    this.restart = restart;
    this.pause = pause;
    this.reveal = reveal;
  }

  play(result: MethodResult): void {
    if (this.closed) { result.error('preview_closed', '动态预览已关闭。', null); return; }
    if (this.broken) { result.error('preview_failed', '动态视频播放失败。', null); return; }
    if (this.pending) { result.error('busy', '动态视频正在播放。', null); return; }
    this.pending = result;
    this.played = false;
    this.revealed = false;
    this.startIfReady();
  }

  prepared(): void {
    if (this.closed || this.broken) return;
    this.ready = true;
    this.startIfReady();
  }

  private startIfReady(): void {
    if (!this.pending || !this.ready || this.running) return;
    this.running = true;
    try { this.restart(); } catch (_) { this.failed(); }
  }

  update(seconds: number): void {
    if (!this.pending || !this.running || !Number.isFinite(seconds) || seconds <= 0) return;
    this.played = true;
  }

  rendered(): void {
    // A real native first-frame event reveals the surface without waiting for
    // a coarse progress tick. It does not by itself prove dynamic playback.
    if (this.pending && this.running && !this.revealed) {
      this.revealed = true;
      this.reveal();
    }
  }

  finish(): void {
    const pending = this.pending;
    this.pending = undefined;
    this.running = false;
    pending?.success(new Map<string, boolean>([['played', this.played]]));
  }

  stop(): void {
    // Pause preserves the prepared source so a future play can seek to zero.
    try { this.pause(); } catch (_) { /* Disposal may already have removed the ArkUI node. */ }
    this.finish();
  }

  failed(): void {
    this.broken = true;
    try { this.pause(); } catch (_) {}
    const pending = this.pending;
    this.pending = undefined;
    this.running = false;
    pending?.error('preview_failed', '动态视频播放失败，静态封面不代表动态播放成功。', null);
  }

  dispose(): void {
    if (this.closed) return;
    this.closed = true;
    this.stop();
  }
}
