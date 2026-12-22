import common from '@ohos.app.ability.common';
import window from '@ohos.window';
import { ComponentContent } from '@ohos.arkui.node';

export class CaptureRequest {
  mode: string;
  stillPath: string;
  videoPath: string;
  limitMs: number;
  reviewVideo: boolean;
  confirmText: string;
  cameraSession: boolean;
  minimumMs: number;
  topInset?: () => number;
  leftInset?: () => number;
  bottomInset?: () => number;
  dismissDialog?: () => void;
  cancelled: boolean = false;
  onBack?: () => boolean;
  cancel?: () => void;
  completed?: (type: string) => void;
  failed?: (error: Error) => void;

  constructor(mode: string, stillPath: string, videoPath: string, limitMs: number,
    reviewVideo: boolean = false, confirmText: string = '使用', cameraSession: boolean = false, minimumMs: number = 0) {
    this.cameraSession = cameraSession;
    this.minimumMs = minimumMs;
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

  private static cover?: CaptureRequest;
  private static deadline: number = -1;

  // Keep the frozen shutter frame above Flutter while it decodes the same JPEG.
  // A stale acknowledgement must never pop a newer camera or an album page.
  static holdPhoto(request: CaptureRequest): void {
    if (CaptureRoute.active !== request || !request.dismissDialog) return;
    CaptureRoute.cover = request;
    CaptureRoute.deadline = setTimeout(() => CaptureRoute.releaseCover(request.stillPath), 2000);
    request.completed?.('photo');
  }

  static releaseCover(path: string): void {
    if (!CaptureRoute.cover || CaptureRoute.cover.stillPath !== path) return;
    const request = CaptureRoute.cover;
    CaptureRoute.cover = undefined;
    clearTimeout(CaptureRoute.deadline);
    request.dismissDialog?.();
  }

  static async open(context: common.UIAbilityContext, request: CaptureRequest,
    contentBuilder?: WrappedBuilder<[]>): Promise<string> {
    const host = await window.getLastWindow(context);
    if (request.cancelled) return '';
    if (CaptureRoute.active) throw new Error('相机正在使用中。');
    if (CaptureRoute.cover) CaptureRoute.releaseCover(CaptureRoute.cover.stillPath);
    CaptureRoute.active = request;
    try {
      return await new Promise<string>((resolve, reject) => {
        request.completed = resolve;
        request.failed = reject;
        if (contentBuilder) {
          const ui = host.getUIContext();
          request.topInset = (): number => ui.px2vp(Math.max(
            host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height,
            host.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT).topRect.height));
          request.leftInset = (): number => ui.px2vp(Math.max(
            host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).leftRect.width,
            host.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT).leftRect.width));
          request.bottomInset = (): number => {
            const system = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
            const navigation = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
            return ui.px2vp(Math.max(system.bottomRect.height, navigation.bottomRect.height));
          };
          const prompt = ui.getPromptAction();
          const content = new ComponentContent<Object>(ui, contentBuilder);
          request.dismissDialog = (): void => {
            request.dismissDialog = undefined;
            prompt.closeCustomDialog(content).catch((error: Error) => reject(error));
          };
          prompt.openCustomDialog(content, {
            alignment: DialogAlignment.Top, autoCancel: false, maskColor: Color.Transparent,
            transition: TransitionEffect.IDENTITY,
            onWillDismiss: (action: DismissDialogAction): void => {
              if (request.onBack?.() || CaptureRoute.cover === request) return;
              action.dismiss();
            },
            onDidDisappear: (): void => { content.dispose(); }
          }).catch((error: Error) => {
            content.dispose();
            reject(error);
          });
          return;
        }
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
