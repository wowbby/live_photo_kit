import common from '@ohos.app.ability.common';
import window from '@ohos.window';

export class CaptureRequest {
  mode: string;
  stillPath: string;
  videoPath: string;
  limitMs: number;
  reviewVideo: boolean;
  confirmText: string;
  cancelled: boolean = false;
  onBack?: () => boolean;
  cancel?: () => void;
  completed?: (type: string) => void;
  failed?: (error: Error) => void;

  constructor(mode: string, stillPath: string, videoPath: string, limitMs: number,
    reviewVideo: boolean = false, confirmText: string = '使用') {
    this.mode = mode;
    this.stillPath = stillPath;
    this.videoPath = videoPath;
    this.limitMs = limitMs;
    this.reviewVideo = reviewVideo;
    this.confirmText = confirmText;
  }
}

export class CaptureRoute {
  static active?: CaptureRequest;

  static async open(context: common.UIAbilityContext, request: CaptureRequest): Promise<string> {
    const host = await window.getLastWindow(context);
    if (request.cancelled) return '';
    if (CaptureRoute.active) throw new Error('相机正在使用中。');
    CaptureRoute.active = request;
    try {
      return await new Promise<string>((resolve, reject) => {
        request.completed = resolve;
        request.failed = reject;
        host.getUIContext().getRouter().pushUrl({ url: 'pages/MediaCapture' }).catch((error: Error) => reject(error));
      });
    } finally {
      request.cancel = undefined;
      request.onBack = undefined;
      request.completed = undefined;
      request.failed = undefined;
      CaptureRoute.active = undefined;
    }
  }
}

// System back is delivered to the host's @Entry, not the nested MediaCapture.
export function handleMediaCaptureBack(): boolean {
  return CaptureRoute.active?.onBack?.() || false;
}
