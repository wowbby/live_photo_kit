package dev.livephoto.kit;

import java.util.Arrays;

public final class CameraSessionPolicyTest {
    public static void main(String[] args) {
        CameraSessionPolicy pinch = new CameraSessionPolicy(Arrays.asList(100, 110, 125, 150, 200, 400), 0);
        check(pinch.scale(1.03f) == 0 && pinch.scale(1.03f) == 1);
        check(pinch.scale(1.3f) == 3 && pinch.scale(1.45f) == 4);
        check(pinch.scale(100f) == 5 && pinch.scale(0.5f) == 4);
        check(pinch.scale(0f) == 4 && pinch.scale(Float.NaN) == 4 && pinch.scale(0.01f) == 0);
        // 720x1280 source: fill portrait previews. A square/unfolded display, playback,
        // and the legacy flow must always retain the entire frame.
        check(CameraSessionPolicy.previewScale(1080, 1600, 720, 1280, true, false) == 1.5f);
        check(CameraSessionPolicy.previewScale(1280, 1280, 720, 1280, true, false) == 1f);
        check(CameraSessionPolicy.previewScale(1920, 1280, 720, 1280, true, false) == 1f);
        check(CameraSessionPolicy.previewScale(1080, 1600, 720, 1280, true, true) == 1.25f);
        check(CameraSessionPolicy.previewScale(1080, 1600, 720, 1280, false, false) == 1.25f);
        check(CameraSessionPolicy.videoBitrate(2500000, 5000, 0, 128000) == 2500000);
        int rate = CameraSessionPolicy.videoBitrate(2500000, 5000, 1048576, 128000);
        check(rate > 1300000 && rate < 1400000);
        check(CameraSessionPolicy.videoBitrate(2500000, 5000, 1048576, 0) == rate + 128000);
        check(CameraSessionPolicy.videoBitrate(2500000, 60000, 64, 128000) == 96000);
        check(CameraSessionPolicy.videoBitrate(2500000, 100, Long.MAX_VALUE, 128000) == 2500000);
        check(CameraSessionPolicy.recordingHint(0, 3000).equals("松开结束  00:00 / 00:03"));
        check(CameraSessionPolicy.recordingHint(1999, 3000).equals("松开结束  00:01 / 00:03"));
        check(CameraSessionPolicy.recordingHint(60000, 61000).equals("松开结束  01:00 / 01:01"));
        check(CameraSessionPolicy.recordingHint(61001, 60000).equals("松开结束  01:00 / 01:00"));
        check(CameraSessionPolicy.shortRecordingHint(0).equals("录像时间过短，请重新录制"));
        check(CameraSessionPolicy.shortRecordingHint(1000).equals("录像至少需要1秒，请重新录制"));
        check(CameraSessionPolicy.shortRecordingHint(1250).equals("录像至少需要1.25秒，请重新录制"));
        check(CameraSessionPolicy.shortRecordingHint(5).equals("录像至少需要0.005秒，请重新录制"));
        System.out.println("Camera session zoom, viewport, bitrate and recording hint tests passed");
    }

    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }
}
