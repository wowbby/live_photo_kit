import { MethodResult } from '@ohos/flutter_ohos';

// Local moving photos must reveal a frame promptly. Camera review has its own
// startup watchdog in Flutter and intentionally runs until the user leaves.
const PREPARE_TIMEOUT_MS = 15000;
const FIRST_FRAME_TIMEOUT_MS = 4000;
const PROGRESS_TIMEOUT_MS = 8000;

/** One pending play per view; a timestamp alone cannot prove visible playback. */
export class InlineMotionSession {
  private pending?: MethodResult;
  private ready: boolean = false;
  private running: boolean = false;
  private progress: number = 0;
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
    this.progress = 0;
    this.revealed = false;
    this.recovered = false;
    if (!this.ready) this.watch(PREPARE_TIMEOUT_MS);
    this.startIfReady();
  }

  awaitingFrame(): boolean { return this.pending !== undefined && !this.revealed; }

  private cancelDeadline(): void {
    if (this.deadline === undefined) return;
    clearTimeout(this.deadline);
    this.deadline = undefined;
  }

  // Surface creation and decoder preparation can outlast the first-frame
  // budget. A stalled preparation or a frozen visible frame must not restart
  // the decoder; only a running player with no visible frame can recover.
  private watch(timeout: number): void {
    if (!this.recover) return;
    this.cancelDeadline();
    const timer = setTimeout((): void => {
      if (this.deadline !== timer || !this.pending) return;
      this.deadline = undefined;
      if (this.running && !this.revealed) this.missingFrame();
      else this.failed();
    }, timeout);
    this.deadline = timer;
  }

  private missingFrame(): void {
    if (!this.awaitingFrame()) return;
    // Never spin on a missing surface, stuck preparation or repeated failure.
    if (!this.running || !this.recover || this.recovered) { this.failed(); return; }
    this.recovered = true;
    this.ready = false;
    this.running = false;
    this.progress = 0;
    this.watch(PREPARE_TIMEOUT_MS);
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
    this.watch(FIRST_FRAME_TIMEOUT_MS);
    try { this.restart(); } catch (_) { this.failed(); }
  }

  update(seconds: number): void {
    if (!this.pending || !this.running || !this.revealed || !Number.isFinite(seconds) || seconds <= this.progress) return;
    this.progress = seconds;
    this.watch(PROGRESS_TIMEOUT_MS);
  }

  rendered(): void {
    // A real native first-frame event reveals the surface without waiting for
    // a coarse progress tick. It does not by itself prove dynamic playback.
    if (this.pending && this.running && !this.revealed) {
      this.revealed = true;
      this.watch(PROGRESS_TIMEOUT_MS);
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
    pending?.success(new Map<string, boolean>([['played', this.progress > 0]]));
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
