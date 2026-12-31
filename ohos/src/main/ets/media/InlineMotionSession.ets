import { MethodResult } from '@ohos/flutter_ohos';

// Local moving photos must reveal a frame promptly. Camera review has its own
// startup watchdog in Flutter and intentionally runs until the user leaves.
const FIRST_FRAME_TIMEOUT_MS = 4000;

/** One pending play per view; a timestamp alone cannot prove visible playback. */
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

  private recover?: () => void;
  private recovered: boolean = false;
  private deadline?: number;

  constructor(restart: () => void, pause: () => void, reveal: () => void, recover?: () => void) {
    this.recover = recover;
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
    this.recovered = false;
    this.watchFirstFrame();
    this.startIfReady();
  }

  awaitingFrame(): boolean { return this.pending !== undefined && !this.revealed; }

  private cancelDeadline(): void {
    if (this.deadline === undefined) return;
    clearTimeout(this.deadline);
    this.deadline = undefined;
  }

  private watchFirstFrame(): void {
    if (!this.recover) return;
    this.cancelDeadline();
    this.deadline = setTimeout((): void => this.missingFrame(), FIRST_FRAME_TIMEOUT_MS);
  }

  private missingFrame(): void {
    if (!this.awaitingFrame()) return;
    // Never spin on a missing surface, stuck preparation or repeated failure.
    if (!this.running || !this.recover || this.recovered) { this.failed(); return; }
    this.recovered = true;
    this.ready = false;
    this.running = false;
    this.played = false;
    this.watchFirstFrame();
    this.recover();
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
    if (this.revealed) this.played = true;
  }

  rendered(): void {
    // A real native first-frame event reveals the surface without waiting for
    // a coarse progress tick. It does not by itself prove dynamic playback.
    if (this.pending && this.running && !this.revealed) {
      this.cancelDeadline();
      this.revealed = true;
      this.reveal();
    }
  }

  completed(): void {
    if (!this.running) return;
    if (this.recover && !this.revealed) { this.missingFrame(); return; }
    this.finish();
  }

  finish(): void {
    this.cancelDeadline();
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
    this.cancelDeadline();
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
