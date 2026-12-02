package dev.livephoto.kit;

/** Duplicate camera results and detachment must never process a second output. */
public final class CaptureRequestStateTest {
    public static void main(String[] args) throws Exception {
        CaptureRequestState state = new CaptureRequestState();
        check(!state.beginProcessing(), "result before launch");
        check(state.beginLaunch(), "first launch");
        check(!state.beginLaunch(), "duplicate launch");
        check(state.beginProcessing(), "first result");
        check(!state.beginProcessing(), "duplicate result");
        check(state.cancel(), "first cancellation");
        check(state.isCancelled(), "worker observes cancellation");
        check(!state.cancel(), "duplicate cancellation");
        check(!state.beginLaunch() && !state.beginProcessing(), "no work after cancel");
        CaptureRequestState preparing = new CaptureRequestState();
        check(preparing.cancel(), "cancel during preparation");
        check(!preparing.beginLaunch() && !preparing.beginProcessing(), "late preparation cannot launch");
        CaptureRequestState waiting = new CaptureRequestState();
        check(waiting.beginLaunch(), "camera waiting");
        Thread detached = new Thread(waiting::cancel);
        detached.start();
        detached.join();
        check(waiting.isCancelled() && !waiting.beginProcessing(), "late result after detach");
        System.out.println("Capture request state: 13 checks passed");
    }
    private static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
