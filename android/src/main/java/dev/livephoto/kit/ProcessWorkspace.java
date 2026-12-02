package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.channels.FileLock;
import java.util.UUID;
import java.util.regex.Pattern;

/** Private, process-owned temporary files. The kernel releases ownership on process death. */
final class ProcessWorkspace {
    private static final Pattern SESSION = Pattern.compile("session-[a-f0-9-]{36}");
    private static final Pattern TICKET = Pattern.compile("[a-f0-9-]{36}\\.video");
    private static final Pattern HANDOFF = Pattern.compile("([0-9]+)-[a-f0-9-]{36}\\.video");
    // An Activity already launched may start after the caller process has been killed.
    private static final long HANDOFF_TTL_MS = 60 * 60 * 1000L;
    private static ProcessWorkspace current;
    private final File handoffs;
    final File media;
    final File camera;
    private final File previews;
    // A reachable lock keeps its channel open for the lifetime of this process.
    private final FileLock owner;

    static synchronized ProcessWorkspace get(File cacheDir) throws IOException {
        if (current == null) current = new ProcessWorkspace(cacheDir.getCanonicalFile());
        return current;
    }

    private ProcessWorkspace(File cacheDir) throws IOException {
        File root = directory(cacheDir, "live_photo_kit_sessions");
        handoffs = directory(root, "handoffs");
        // Serialize session publication and scavenging so another process can never observe
        // a new directory before its owner has obtained the lifetime lock.
        try (RandomAccessFile registry = new RandomAccessFile(new File(root, ".registry"), "rw");
             FileLock ignored = registry.getChannel().lock()) {
            File[] entries = root.listFiles();
            if (entries != null) for (File entry : entries) {
                if (SESSION.matcher(entry.getName()).matches() && entry.isDirectory()
                        && entry.getCanonicalFile().equals(entry)) reapIfAbandoned(entry);
            }
            File[] tickets = handoffs.listFiles();
            if (tickets != null) for (File ticket : tickets) {
                java.util.regex.Matcher match = HANDOFF.matcher(ticket.getName());
                if (match.matches() && ticket.isFile()) {
                    try {
                        if (Long.parseLong(match.group(1)) < System.currentTimeMillis() - HANDOFF_TTL_MS) ticket.delete();
                    } catch (NumberFormatException ignoredTimestamp) { /* Unrecognized file. */ }
                }
            }
            File session = directory(root, "session-" + UUID.randomUUID());
            media = directory(session, "media");
            camera = directory(session, "camera");
            previews = directory(session, "previews");
            RandomAccessFile marker = new RandomAccessFile(new File(session, ".owner"), "rw");
            try { owner = marker.getChannel().lock(); }
            catch (IOException | RuntimeException e) { marker.close(); throw e; }
        }
        // Pre-session versions used this dedicated flat camera directory.
        File legacy = new File(cacheDir, "live_photo_kit_camera");
        if (legacy.equals(legacy.getCanonicalFile())) {
            File[] files = legacy.listFiles();
            if (files != null) for (File file : files) {
                if (file.getName().matches("capture--?[0-9]+\\.(jpg|mp4)") && file.isFile()) file.delete();
            }
        }
    }

    private static File directory(File parent, String name) throws IOException {
        File dir = new File(parent, name);
        if (!dir.equals(dir.getCanonicalFile()) || (!dir.isDirectory() && !dir.mkdir() && !dir.isDirectory()))
            throw new IOException("无法创建媒体缓存目录");
        return dir;
    }

    private static void reapIfAbandoned(File dir) throws IOException {
        File marker = new File(dir, ".owner");
        if (!marker.equals(marker.getCanonicalFile())) return;
        try (RandomAccessFile file = new RandomAccessFile(marker, "rw");
             FileLock lock = file.getChannel().tryLock()) {
            if (lock != null) deleteTree(dir);
        }
    }

    private static void deleteTree(File file) throws IOException {
        if (file.isDirectory() && file.equals(file.getCanonicalFile())) {
            File[] children = file.listFiles();
            if (children != null) for (File child : children) deleteTree(child);
        }
        file.delete();
    }

    interface Link { void create(File source, File destination) throws IOException; }

    File pinVideo(LocalPairSource.Snapshot source, Link link) throws IOException {
        File staging = new File(previews, UUID.randomUUID() + ".video");
        try {
            boolean linked = false;
            try {
                link.create(source.file, staging);
                linked = true;
            } catch (IOException denied) {
                // Some Android data partitions forbid hard links. Copy on the plugin worker.
                source.copyTo(staging);
            }
            // A successful link must refer to the validated inode, even if the source changed.
            if (linked && !source.identity.unchanged(source.access.lstat(staging))) throw new LocalPairSource.Changed();
            File ticket = new File(handoffs, System.currentTimeMillis() + "-" + UUID.randomUUID() + ".video");
            if (!staging.renameTo(ticket)) throw new IOException("无法准备视频预览");
            return ticket;
        } finally { staging.delete(); }
    }

    File receiveVideo(String path) throws IOException {
        File ticket = path == null ? null : new File(path);
        if (ticket == null || !handoffs.equals(ticket.getParentFile()) || !HANDOFF.matcher(ticket.getName()).matches()
                || !ticket.equals(ticket.getCanonicalFile()) || !ticket.isFile()) throw new IOException("视频预览已失效");
        // Atomic ownership transfer. No second copy, even when the producing filesystem refused a link.
        File playback = new File(previews, UUID.randomUUID() + ".video");
        if (!ticket.renameTo(playback)) throw new IOException("视频预览已失效");
        return playback;
    }

    File resumeVideo(String path) throws IOException {
        File file = path == null ? null : new File(path);
        if (file == null || !previews.equals(file.getParentFile()) || !TICKET.matcher(file.getName()).matches()
                || !file.equals(file.getCanonicalFile()) || !file.isFile()) return null;
        return file;
    }
}
