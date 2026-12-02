package dev.livephoto.kit;

import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** Exercise actual kernel locks and links across independent JVMs, including abrupt death. */
public final class ProcessWorkspaceTest {
    private static final ProcessWorkspace.Link LINK =
            (source, destination) -> Files.createLink(destination.toPath(), source.toPath());

    public static void main(String[] args) throws Exception {
        if (args.length > 0) {
            ProcessWorkspace ws = ProcessWorkspace.get(new File(args[1]));
            if (args[0].startsWith("producer")) {
                ResourceCache cache = ResourceCache.forProcess(ws.media);
                File dir = cache.createDirectory();
                File image = new File(dir, "still.jpg");
                File movie = new File(dir, "video.mp4");
                Files.write(image.toPath(), new byte[]{1});
                Files.write(movie.toPath(), new byte[]{4, 5, 6});
                Map<String, Object> entry = new HashMap<>();
                entry.put("stillPath", image.getPath());
                entry.put("videoPath", movie.getPath());
                entry.put("status", "verified");
                entry.put("canPreview", true);
                entry.put("resources", Arrays.asList(resource(image), resource(movie)));
                cache.put("1", "v1", dir, entry);
                if (cache.pinPreview("1", movie.getPath()) == null) throw new AssertionError("lease");
                File unconfirmed = new File(ws.camera, "capture.mp4");
                Files.write(unconfirmed.toPath(), new byte[]{7});
                LocalPairSource.Snapshot snapshot = LocalPairSource.prepare(movie.getPath(), new File[]{ws.media},
                        Long.MAX_VALUE, new LocalPairSource.Expected(null, null), new LocalPairCopyTest.HostAccess());
                File ticket = ws.pinVideo(snapshot, args[0].equals("producer") ? LINK
                        : (source, destination) -> { throw new IOException("OEM refuses hard links"); });
                System.out.println(ticket);
                System.out.println(unconfirmed);
                System.out.println(movie);
                System.out.flush();
                System.in.read();
            }
            return;
        }

        File root = Files.createTempDirectory("live-photo-processes").toFile().getCanonicalFile();
        try {
            checkUpgradeCleanup(root);
            for (String mode : new String[]{"producer", "producer-copy"}) validateHandoff(root, mode);
        } finally {
            try (java.util.stream.Stream<java.nio.file.Path> tree = Files.walk(root.toPath())) {
                tree.sorted(Comparator.reverseOrder()).forEach(path -> path.toFile().delete());
            }
        }
        System.out.println("Process workspaces: lease, link/copy handoff after producer death, crash cleanup and restore passed");
    }

    private static void checkUpgradeCleanup(File root) throws Exception {
        File oldCamera = new File(root, "live_photo_kit_camera");
        File unowned = new File(root, "motion/" + UUID.randomUUID() + "/original.jpg");
        File handoffs = new File(root, "live_photo_kit_sessions/handoffs");
        Files.createDirectories(oldCamera.toPath());
        Files.createDirectories(unowned.getParentFile().toPath());
        Files.createDirectories(handoffs.toPath());
        File oldRecording = new File(oldCamera, "capture-12345.mp4");
        File custom = new File(oldCamera, "other.mp4");
        File expired = new File(handoffs, "1-" + UUID.randomUUID() + ".video");
        for (File file : new File[]{oldRecording, custom, expired, unowned}) {
            Files.write(file.toPath(), new byte[]{1});
        }
        check(run("sweep", root).waitFor() == 0, "upgrade sweep");
        check(!oldRecording.exists() && !expired.exists(), "orphan cleanup");
        check(custom.isFile() && unowned.isFile(), "unowned cache files were deleted");
    }

    private static void validateHandoff(File root, String mode) throws Exception {
        Process producer = run(mode, root);
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(producer.getInputStream()))) {
            File ticket = new File(reader.readLine());
            File pending = new File(reader.readLine());
            File original = new File(reader.readLine());
            ProcessWorkspace receiver = ProcessWorkspace.get(root);
            check(pending.isFile() && original.isFile(), "live producer was swept");
            producer.destroyForcibly().waitFor();
            check(run("sweep", root).waitFor() == 0, "sweeper");
            check(!pending.exists() && !original.exists() && ticket.exists(), "live handoff lost or dead producer not reclaimed");
            File opened = receiver.receiveVideo(ticket.getPath());
            check(receiver.resumeVideo(opened.getPath()).equals(opened),"restore Activity");
            check(receiver.resumeVideo(ticket.getPath()) == null, "cannot restore sender-owned ticket");
            boolean rejected = false;
            try { receiver.receiveVideo(original.getPath()); } catch (IOException e) { rejected = true; }
            check(rejected, "raw path accepted as handoff");
            check(!ticket.exists(), "ticket not consumed");
            check(Arrays.equals(Files.readAllBytes(opened.toPath()), new byte[]{4, 5, 6}),
                    "preview bytes lost when sender died");
        } finally {
            producer.destroyForcibly();
        }
    }

    private static Map<String, Object> resource(File file) {
        Map<String, Object> result = new HashMap<>();
        result.put("path", file.getPath());
        result.put("bytes", file.length());
        return result;
    }

    private static Process run(String mode, File root) throws IOException {
        return new ProcessBuilder(new File(System.getProperty("java.home"), "bin/java").getPath(),
                "-cp", System.getProperty("java.class.path"), ProcessWorkspaceTest.class.getName(), mode, root.getPath())
                .redirectError(ProcessBuilder.Redirect.INHERIT).start();
    }
    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }
}
