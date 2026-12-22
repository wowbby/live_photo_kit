package dev.livephoto.kit;

import java.math.BigDecimal;
import java.util.List;
import java.util.Locale;

/** Converts a continuous pinch into one of the real, often non-linear, lens ratios. */
final class CameraSessionPolicy {
    private final List<Integer> ratios;
    private double requested;

    CameraSessionPolicy(List<Integer> ratios, int current) {
        this.ratios = ratios;
        requested = ratios.get(current);
    }

    int scale(float factor) {
        int last = ratios.size() - 1;
        if (factor > 0 && !Float.isInfinite(factor)) {
            requested = Math.max(ratios.get(0), Math.min(ratios.get(last), requested * factor));
        }
        // Keep the unclipped fractional ratio between events. Rounding every individual
        // delta to a lens step makes leisurely pinches appear unresponsive.
        int i = 0;
        while (i < last && requested > (ratios.get(i) + ratios.get(i + 1)) / 2.0) i++;
        return i;
    }

    /** Use a single factor on both axes, even when a folded display changes shape. */
    static float previewScale(int width, int height, int sourceWidth, int sourceHeight,
                              boolean cameraSession, boolean reviewing) {
        float x = (float) width / sourceWidth;
        float y = (float) height / sourceHeight;
        return cameraSession && !reviewing && width < height ? Math.max(x, y) : Math.min(x, y);
    }

    static String recordingHint(long elapsedMs, long limitMs) {
        long seconds = Math.min(elapsedMs, limitMs) / 1000;
        long limit = limitMs / 1000;
        return String.format(Locale.ROOT, "松开结束  %02d:%02d / %02d:%02d",
                seconds / 60, seconds % 60, limit / 60, limit % 60);
    }

    static String shortRecordingHint(long minimumMs) {
        if (minimumMs <= 0) return "录像时间过短，请重新录制";
        String seconds = BigDecimal.valueOf(minimumMs, 3).stripTrailingZeros().toPlainString();
        return "录像至少需要" + seconds + "秒，请重新录制";
    }

    /** Reserve mux overhead and the audio track before computing the video budget. */
    static int videoBitrate(int qualityLimit, long durationMs, long maxBytes, int audioBitrate) {
        if (maxBytes <= 0) return qualityLimit;
        if (durationMs <= 0) throw new IllegalArgumentException("Missing video duration");
        double budget = (maxBytes - 4096.0) * 8000.0 * 0.90 / durationMs;
        return Math.min(qualityLimit, Math.max(96000, (int) (budget - audioBitrate)));
    }
}
