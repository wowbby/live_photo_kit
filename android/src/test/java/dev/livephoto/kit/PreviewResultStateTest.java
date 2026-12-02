package dev.livephoto.kit;

import java.util.ArrayList;
import java.util.List;

/** Exercises the channel outcome and single-reply contract, independent of Android UI. */
public final class PreviewResultStateTest {
    private static int count;

    public static void main(String[] args) {
        PreviewResultState state = new PreviewResultState();
        List<PreviewResultState.Outcome> replies = new ArrayList<>();
        require(state.begin(replies::add), "first preview accepted");
        require(!state.begin(outcome -> { throw new AssertionError("busy request replaced active reply"); }), "concurrent preview rejected");
        state.complete(true, true, null);
        require(replies.size() == 1 && !state.isPending(), "successful close replies once and clears busy state");
        require(replies.get(0).errorCode == null && replies.get(0).details.get("opened") && replies.get(0).details.get("played"), "rendered result preserved");
        state.complete(false, false, null);
        require(replies.size() == 1, "duplicate or restored result without a pending channel is ignored");

        state.begin(replies::add);
        state.complete(false, false, null);
        require(replies.get(1).errorCode == null && !replies.get(1).details.get("opened") && !replies.get(1).details.get("played"), "system cancellation does not claim opened or played");
        state.begin(replies::add);
        state.complete(true, false, null);
        require(replies.get(2).details.get("opened") && !replies.get(2).details.get("played"), "close before render does not claim playback");

        state.begin(replies::add);
        state.complete(false, true, "decoder failed");
        PreviewResultState.Outcome failed = replies.get(3);
        require("playback_failed".equals(failed.errorCode) && "decoder failed".equals(failed.errorMessage), "player failure is a channel error");
        require(failed.details.get("opened") && failed.details.get("played"), "player error preserves prior rendered evidence");

        state.begin(replies::add);
        state.launchFailed("activity unavailable");
        require("preview_failed".equals(replies.get(4).errorCode) && replies.get(4).details == null && !state.isPending(), "launch failure permits retry");
        state.begin(replies::add);
        state.activityClosed();
        state.complete(true, true, null);
        state.activityClosed();
        require(replies.size() == 6 && "activity_closed".equals(replies.get(5).errorCode), "host destruction and late delivery cannot reply twice");

        state.begin(outcome -> require(state.begin(replies::add), "completion clears state before invoking callback"));
        state.complete(true, true, null);
        require(state.isPending(), "reentrant next request remains pending");
        state.complete(true, false, null);
        require(replies.size() == 7, "new request receives its own result");
        System.out.println("PASS: " + count + " preview result state checks.");
    }

    private static void require(boolean ok, String label) {
        if (!ok) throw new AssertionError(label);
        count++;
    }
}
