package dev.livephoto.kit;

public final class CaptureOrientationTest {
    public static void main(String[] args) {
        int[] angles = {0, 90, 180, 270};
        int[] back = {90, 180, 270, 0}, front = {270, 180, 90, 0};
        for (int i = 0; i < angles.length; i++) {
            if (CaptureOrientation.output(90, false, angles[i]) != back[i]
                    || CaptureOrientation.output(270, true, angles[i]) != front[i])
                throw new AssertionError("direction " + angles[i]);
        }
        if (CaptureOrientation.quadrant(44) != 0 || CaptureOrientation.quadrant(45) != 90
                || CaptureOrientation.quadrant(359) != 0) throw new AssertionError("rounding");
        System.out.println("Capture orientation: both cameras at four physical angles passed");
    }
}
