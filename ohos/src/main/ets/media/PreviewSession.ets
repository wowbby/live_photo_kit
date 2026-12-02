import { MethodResult } from '@ohos/flutter_ohos';

// One native route owns the pending Flutter call until the user leaves it.
export class PreviewSession {
  static result?: MethodResult;
  static videoPath: string = '';
  static stillPath: string = '';
  static played: boolean = false;
  static playOnce: boolean = false;
  static error: string = '';
  static onFinish?: () => void;

  static begin(result: MethodResult, videoPath: string, stillPath: string, playOnce: boolean = false, onFinish?: () => void): void {
    PreviewSession.onFinish = onFinish;
    PreviewSession.result = result;
    PreviewSession.videoPath = videoPath;
    PreviewSession.stillPath = stillPath;
    PreviewSession.played = false;
    PreviewSession.playOnce = playOnce;
    PreviewSession.error = '';
  }

  static finish(): void {
    const result = PreviewSession.result;
    PreviewSession.result = undefined;
    const cleanup = PreviewSession.onFinish;
    PreviewSession.onFinish = undefined;
    if (cleanup) cleanup();
    if (!result) {
      return;
    }
    if (PreviewSession.error.length > 0) {
      result.error('preview_failed', PreviewSession.error, null);
    } else {
      result.success(new Map<string, boolean>([
        ['opened', true], ['played', PreviewSession.played]
      ]));
    }
  }
}
