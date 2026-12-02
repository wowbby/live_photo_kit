package dev.livephoto.kit;

import java.io.*;
import java.nio.file.Files;

public final class StandaloneStillTest {
    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("standalone-still").toFile();
        File original = new File(root, "original.jpg"), video = new File(root, "preview.mp4"), output = new File(root, "image.jpg");
        Files.write(original.toPath(), new byte[]{1, 2, 3});
        Files.write(video.toPath(), new byte[]{4, 5});
        try {
            StandaloneStill failed = StandaloneStill.prepare(original, output, destination -> {
                Files.write(destination.toPath(), new byte[]{1});
                throw new IOException("unsupported metadata rewrite");
            });
            if (!failed.file.equals(original) || failed.deliveryReady || failed.warning == null || output.exists()
                    || original.length() != 3 || video.length() != 2) throw new AssertionError("extraction failure lost verified resources");
            StandaloneStill decoded = StandaloneStill.prepare(original, output, destination -> {
                Files.write(destination.toPath(), new byte[]{2});
                throw new IllegalStateException("decode failed");
            });
            if (!decoded.file.equals(original) || decoded.deliveryReady || output.exists()) throw new AssertionError("decode failure advertised delivery image");
            StandaloneStill success = StandaloneStill.prepare(original, output, destination -> Files.write(destination.toPath(), new byte[]{3}));
            if (!success.deliveryReady || !success.file.equals(output) || success.warning != null) throw new AssertionError("valid independent still rejected");
            System.out.println("Standalone still: 3 extraction/decode/resource preservation checks passed");
        } finally { output.delete(); video.delete(); original.delete(); root.delete(); }
    }
}
