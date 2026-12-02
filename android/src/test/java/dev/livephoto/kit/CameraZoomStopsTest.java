package dev.livephoto.kit;

import java.util.Arrays;
import java.util.Collections;
import java.util.List;

public final class CameraZoomStopsTest {
    public static void main(String[] args) {
        expect(null);
        expect(Collections.emptyList());
        expect(Arrays.asList(100));
        expect(Arrays.asList(100, 100));
        expect(Arrays.asList(100, 110, 140, 160), 0, 3);
        expect(Arrays.asList(100, 160, 200, 240), 0, 2, 3);
        expect(Arrays.asList(50, 100, 200, 300, 500), 0, 1, 2, 3);
        expect(Arrays.asList(100, 160, 195, 204, 298, 360), 0, 3, 4);
        expect(Arrays.asList(100, 1000), 0, 1);
        expect(Arrays.asList(100, 199, 299), 0, 1, 2);
        expect(Arrays.asList(100, 199, 200, 201, 299, 300), 0, 2, 5);
        expect(Arrays.asList(99, 100, 101));
        expectLabel(100, "1");
        expectLabel(199, "2");
        expectLabel(299, "3");
        expectLabel(160, "1.6");
        expectLabel(294, "2.9");
        System.out.println("Camera zoom stop and label tests passed");
    }

    private static void expectLabel(int ratio, String expected) {
        String actual = CameraZoomStops.label(ratio);
        if (!expected.equals(actual)) throw new AssertionError(ratio + "% produced " + actual);
    }

    private static void expect(List<Integer> ratios, Integer... expected) {
        List<Integer> result = CameraZoomStops.indices(ratios);
        if (!result.equals(Arrays.asList(expected))) throw new AssertionError(ratios + " produced " + result);
    }
}
