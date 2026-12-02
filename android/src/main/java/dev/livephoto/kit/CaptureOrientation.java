package dev.livephoto.kit;

/** OrientationEventListener reports clockwise device angle from its natural orientation. */
final class CaptureOrientation {
    static int quadrant(int degrees) {
        return ((degrees + 45) / 90 * 90) % 360;
    }

    static int output(int sensor, boolean front, int deviceDegrees) {
        return (sensor + (front ? -deviceDegrees : deviceDegrees) + 360) % 360;
    }
}
