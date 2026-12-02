package dev.livephoto.kit;

/** Main-thread request transitions; cancellation is also observed by the file worker. */
final class CaptureRequestState {
    private volatile boolean cancelled;
    private boolean launched;
    private boolean processing;

    synchronized boolean beginLaunch() {
        if (cancelled || launched) return false;
        launched = true;
        return true;
    }

    synchronized boolean beginProcessing() {
        if (cancelled || !launched || processing) return false;
        processing = true;
        return true;
    }

    synchronized boolean cancel() {
        if (cancelled) return false;
        cancelled = true;
        return true;
    }

    boolean isCancelled() { return cancelled; }
}
