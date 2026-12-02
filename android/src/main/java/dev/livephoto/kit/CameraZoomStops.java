package dev.livephoto.kit;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.TreeMap;
import java.util.TreeSet;

/** Converts camera ratios (100 = 1×) to readable stops without changing the hardware indices. */
final class CameraZoomStops {
    private static int tenths(int percent) {
        return (int) Math.round(percent / 10.0);
    }

    static String label(int percent) {
        int value = tenths(percent);
        return value % 10 == 0 ? Integer.toString(value / 10) : (value / 10) + "." + (value % 10);
    }

    static List<Integer> indices(List<Integer> ratios) {
        if (ratios == null) return Collections.emptyList();
        TreeMap<Integer, Integer> available = new TreeMap<>();
        for (int i = 0; i < ratios.size(); i++) {
            Integer ratio = ratios.get(i);
            if (ratio == null || ratio <= 0) continue;
            int stop = tenths(ratio);
            Integer previous = available.get(stop);
            // If multiple hardware settings would have the same label, use the closest one.
            long nominal = stop * 10L;
            if (previous == null || Math.abs(ratio - nominal) < Math.abs(ratios.get(previous) - nominal)) {
                available.put(stop, i);
            }
        }
        if (available.size() < 2) return Collections.emptyList();

        TreeSet<Integer> visible = new TreeSet<>();
        visible.add(available.firstKey());
        for (int target : new int[] {10, 20, 30}) {
            Integer lower = available.floorKey(target);
            Integer upper = available.ceilingKey(target);
            if (lower != null && upper != null) {
                visible.add(target - lower <= upper - target ? lower : upper);
            }
        }
        // Include intermediate lens limits such as 1.6×, or a second widely separated preset.
        if (available.lastKey() < 30 || visible.size() == 1) visible.add(available.lastKey());
        List<Integer> indices = new ArrayList<>();
        for (int stop : visible) indices.add(available.get(stop));
        return indices;
    }
}
