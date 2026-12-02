package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;

/** Missing path checks would permit overwrites or writes through links. */
public final class CaptureDestinationTest {
    public static void main(String[] args) throws Exception {
        File fixture = Files.createTempDirectory("capture-destination").toFile().getCanonicalFile();
        try {
            File home = new File(fixture, "app");
            File session = new File(home, "app_flutter/.photo_kit_drafts/session_test");
            if (!session.mkdirs()) throw new AssertionError("fixture");
            File marker = new File(session, ".owner.json");
            Files.write(marker.toPath(), "{\"owner\":\"live_photo_kit\",\"schemaVersion\":1}".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            File target = new File(session, "capture.jpg");
            if (!CaptureDestination.validate(target.getPath(), home).equals(target)) throw new AssertionError("managed target rejected");
            File movie = new File(session, "capture.mp4");
            if (!CaptureDestination.validateVideo(movie.getPath(), home).equals(movie)) throw new AssertionError("managed video rejected");
            rejected(movie.getPath(), home);
            try {
                CaptureDestination.validateVideo(target.getPath(), home);
                throw new AssertionError("video accepted JPEG extension");
            } catch (IOException expected) { }
            Files.write(movie.toPath(), new byte[]{7});
            try {
                CaptureDestination.validateVideo(movie.getPath(), home);
                throw new AssertionError("video can overwrite existing output");
            } catch (IOException expected) { }
            rejected(null, home);
            rejected("capture.jpg", home);
            rejected(new File(home, "settings.jpg").getPath(), home);
            rejected(new File(session, "capture.png").getPath(), home);
            rejected(new File(session, "../session_test/capture.jpg").getPath(), home);
            Files.write(target.toPath(), new byte[]{7});
            rejected(target.getPath(), home);
            if (Files.readAllBytes(target.toPath())[0] != 7) throw new AssertionError("overwrote file");
            Files.delete(target.toPath());
            Files.createSymbolicLink(target.toPath(), new File(fixture, "absent").toPath());
            rejected(target.getPath(), home);
            Files.delete(target.toPath());
            File alias = new File(session.getParent(), "session_link");
            Files.createSymbolicLink(alias.toPath(), session.toPath());
            rejected(new File(alias, "capture.jpg").getPath(), home);
            File outside = new File(fixture, ".photo_kit_drafts/session_outside");
            outside.mkdirs();
            Files.write(new File(outside, ".owner.json").toPath(), "{}".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            rejected(new File(outside, "capture.jpg").getPath(), home);
            Files.delete(marker.toPath());
            rejected(target.getPath(), home);
            Files.createSymbolicLink(marker.toPath(), new File(outside, ".owner.json").toPath());
            rejected(target.getPath(), home);
            System.out.println("Capture destination: 16 checks passed");
        } finally {
            try (java.util.stream.Stream<java.nio.file.Path> paths = Files.walk(fixture.toPath())) {
                paths.sorted(java.util.Comparator.reverseOrder()).forEach(path -> {
                    try { Files.delete(path); } catch (IOException e) { throw new RuntimeException(e); }
                });
            }
        }
    }
    private static void rejected(String path, File home) throws Exception {
        try { CaptureDestination.validate(path, home); }
        catch (IOException expected) { return; }
        throw new AssertionError("accepted unsafe capture destination: " + path);
    }
}
