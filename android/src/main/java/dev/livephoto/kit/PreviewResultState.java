package dev.livephoto.kit;

import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

/** Main-thread owner of the one pending Flutter preview reply. */
public final class PreviewResultState {
    public interface Reply { void complete(Outcome outcome); }

    private Reply pending;

    public boolean isPending() { return pending != null; }

    public boolean begin(Reply reply) {
        if (pending != null) return false;
        pending = reply;
        return true;
    }

    public void complete(boolean opened, boolean played, String error) {
        Map<String, Boolean> details = new HashMap<>();
        details.put("opened", error != null || opened);
        details.put("played", played);
        deliver(new Outcome(error == null ? null : "playback_failed", error,
                Collections.unmodifiableMap(details)));
    }

    public void launchFailed(String message) {
        deliver(new Outcome("preview_failed", message, null));
    }

    public void activityClosed() {
        deliver(new Outcome("activity_closed", "预览所属页面已关闭", null));
    }

    private void deliver(Outcome outcome) {
        Reply reply = pending;
        pending = null;
        if (reply != null) reply.complete(outcome);
    }

    public static final class Outcome {
        public final String errorCode;
        public final String errorMessage;
        public final Map<String, Boolean> details;

        private Outcome(String errorCode, String errorMessage, Map<String, Boolean> details) {
            this.errorCode = errorCode;
            this.errorMessage = errorMessage;
            this.details = details;
        }
    }
}
