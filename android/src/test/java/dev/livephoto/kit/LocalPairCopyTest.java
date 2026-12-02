package dev.livephoto.kit;

import java.io.*;
import java.nio.channels.*;
import java.nio.file.*;
import java.nio.file.attribute.FileTime;
import java.security.MessageDigest;
import java.util.*;

/** Host filesystem tests for the shared copier; Android's Os adapter is compile-checked separately. */
public final class LocalPairCopyTest {
    interface Action { void run() throws IOException; }
    static final class HostAccess implements LocalPairSource.Access {
        Action beforeOpen, afterOpen, duringRead;
        public LocalPairSource.Identity lstat(File file) throws IOException {
            Map<String, Object> stat = Files.readAttributes(file.toPath(), "unix:dev,ino,size,lastModifiedTime,isRegularFile,isDirectory", LinkOption.NOFOLLOW_LINKS);
            return new LocalPairSource.Identity(((Number) stat.get("dev")).longValue(), ((Number) stat.get("ino")).longValue(),
                ((Number) stat.get("size")).longValue(), ((FileTime) stat.get("lastModifiedTime")).to(java.util.concurrent.TimeUnit.NANOSECONDS),
                (boolean) stat.get("isRegularFile"), (boolean) stat.get("isDirectory"));
        }
        public LocalPairSource.Opened openNoFollow(File file) throws IOException {
            if (beforeOpen != null) beforeOpen.run();
            final LocalPairSource.Identity openedIdentity = lstat(file);
            FileChannel channel = FileChannel.open(file.toPath(), StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS);
            if (afterOpen != null) afterOpen.run();
            InputStream input = new FilterInputStream(Channels.newInputStream(channel)) {
                boolean first = true;
                public int read(byte[] bytes) throws IOException {
                    if (first) { first = false; if (duringRead != null) duringRead.run(); }
                    return super.read(bytes);
                }
            };
            return new LocalPairSource.Opened() {
                public InputStream stream() { return input; }
                public LocalPairSource.Identity identity() throws IOException {
                    // The host cannot expose fstat portably. Preserve the opened identity; the
                    // real Android adapter gets all fields directly from Os.fstat on each call.
                    return new LocalPairSource.Identity(openedIdentity.device, openedIdentity.inode, channel.size(),
                        openedIdentity.modified, openedIdentity.regular, openedIdentity.directory);
                }
                public void close() throws IOException { input.close(); }
            };
        }
    }
    static int checks;
    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("pair-copy").toFile().getCanonicalFile();
        File folder = new File(root, "files/nested"); folder.mkdirs();
        File source = new File(folder, "image"), output = new File(root, "output");
        byte[] bytes = {1, 2, 3, 4};
        try {
            Files.write(source.toPath(), bytes);
            HostAccess access = new HostAccess();
            changed(() -> snapshot(new File(folder, "missing"), root, new LocalPairSource.Expected(null, null), access), output, "initial missing source");
            File empty = new File(folder, "empty"); Files.write(empty.toPath(), new byte[0]);
            changed(() -> snapshot(empty, root, new LocalPairSource.Expected(null, null), access), output, "initial empty source");
            File dangling = new File(folder, "dangling"); Files.createSymbolicLink(dangling.toPath(), new File(folder, "absent").toPath());
            try { snapshot(dangling, root, new LocalPairSource.Expected(null, null), access); throw new AssertionError("dangling link accepted"); }
            catch (LocalPairSource.Invalid expected) { checks++; }
            StringBuilder hash = new StringBuilder();
            for (byte b : MessageDigest.getInstance("SHA-256").digest(bytes)) hash.append(String.format("%02x", b & 255));
            snapshot(source, root, new LocalPairSource.Expected(4, hash.toString().toUpperCase()), access).copyTo(output);
            check(Arrays.equals(bytes, Files.readAllBytes(output.toPath())), "exact copy with uppercase hash"); output.delete();
            for (Object value : new Object[]{0, -1, 1.5, "4", true}) {
                try { new LocalPairSource.Expected(value, null); throw new AssertionError("bad byte expectation accepted"); }
                catch (IllegalArgumentException expected) { checks++; }
            }
            for (Object value : new Object[]{"", "123", "g".repeat(64), 42}) {
                try { new LocalPairSource.Expected(null, value); throw new AssertionError("bad hash accepted"); }
                catch (IllegalArgumentException expected) { checks++; }
            }
            changed(() -> snapshot(source, root, new LocalPairSource.Expected(3, null), access), output, "expected size");
            changed(() -> snapshot(source, root, new LocalPairSource.Expected(null, "0".repeat(64)), access).copyTo(output), output, "hash mismatch");
            LocalPairSource.Snapshot replaced = snapshot(source, root, new LocalPairSource.Expected(null, null), access);
            Files.delete(source.toPath()); Files.write(source.toPath(), bytes);
            // Keep the old inode allocated while replacing; inode reuse is otherwise valid.
            File saved = new File(folder, "saved"); Files.move(source.toPath(), saved.toPath());
            replaced = snapshot(saved, root, new LocalPairSource.Expected(null, null), access);
            File savedAgain = new File(folder, "saved-again"); Files.move(saved.toPath(), savedAgain.toPath()); Files.write(saved.toPath(), bytes);
            LocalPairSource.Snapshot replacement = replaced;
            changed(() -> replacement.copyTo(output), output, "same size inode replacement");
            changed(() -> {
                try (LocalPairSource.Opened ignored = replacement.openVerified()) {
                    throw new AssertionError("replaced recording reopened");
                }
            }, output, "stale recording cannot be selected for replay");
            Files.write(source.toPath(), bytes);
            LocalPairSource.Snapshot recording = snapshot(source, root, new LocalPairSource.Expected(null, null), access);
            try (LocalPairSource.Opened held = recording.openVerified()) {
                Files.delete(source.toPath());
                Files.write(source.toPath(), new byte[]{9});
                check(held.stream().read() == bytes[0], "player descriptor retains the recorded file across unlink");
            }
            LocalPairSource.Snapshot growing = snapshot(source, root, new LocalPairSource.Expected(null, null), accessForSource(source, bytes));
            changed(() -> growing.copyTo(output), output, "growth bounded by reservation");
            Files.write(source.toPath(), bytes);
            HostAccess disappears = new HostAccess();
            disappears.beforeOpen = () -> Files.delete(source.toPath());
            LocalPairSource.Snapshot disappearing = snapshot(source, root, new LocalPairSource.Expected(null, null), disappears);
            changed(() -> disappearing.copyTo(output), output, "source disappears during open");
            Files.write(source.toPath(), bytes);
            HostAccess duringOpen = new HostAccess();
            duringOpen.beforeOpen = () -> { Files.move(source.toPath(), new File(folder, "old-open").toPath()); Files.write(source.toPath(), bytes); };
            LocalPairSource.Snapshot openRace = snapshot(source, root, new LocalPairSource.Expected(null, null), duringOpen);
            changed(() -> openRace.copyTo(output), output, "opened descriptor identity mismatch");
            HostAccess afterOpen = new HostAccess();
            afterOpen.afterOpen = () -> { Files.move(source.toPath(), new File(folder, "old-after").toPath()); Files.write(source.toPath(), bytes); };
            LocalPairSource.Snapshot afterRace = snapshot(source, root, new LocalPairSource.Expected(null, null), afterOpen);
            changed(() -> afterRace.copyTo(output), output, "path replaced after descriptor open");
            HostAccess mutate = new HostAccess();
            mutate.duringRead = () -> { Files.write(source.toPath(), new byte[]{9, 8, 7, 6}); Files.setLastModifiedTime(source.toPath(), FileTime.fromMillis(1000)); };
            LocalPairSource.Snapshot mutation = snapshot(source, root, new LocalPairSource.Expected(null, null), mutate);
            changed(() -> mutation.copyTo(output), output, "same size in-place modification");
            HostAccess directoryRace = new HostAccess();
            directoryRace.beforeOpen = () -> {
                File moved = new File(root, "moved"); Files.move(folder.toPath(), moved.toPath());
                Files.createSymbolicLink(folder.toPath(), moved.toPath());
            };
            LocalPairSource.Snapshot directory = snapshot(source, root, new LocalPairSource.Expected(null, null), directoryRace);
            changed(() -> directory.copyTo(output), output, "ancestor swapped to symlink around open");
            System.out.println("Local pair copy: " + checks + " integrity/expectation/race checks passed");
        } finally {
            try (java.util.stream.Stream<Path> paths = Files.walk(root.toPath())) {
                paths.sorted(Comparator.reverseOrder()).forEach(path -> { try { Files.delete(path); } catch (IOException error) { throw new RuntimeException(error); } });
            }
        }
    }
    static HostAccess accessForSource(File source, byte[] bytes) throws IOException {
        Files.write(source.toPath(), bytes);
        HostAccess access = new HostAccess();
        access.duringRead = () -> Files.write(source.toPath(), new byte[]{5, 6}, StandardOpenOption.APPEND);
        return access;
    }
    static LocalPairSource.Snapshot snapshot(File source, File root, LocalPairSource.Expected expected, HostAccess access) throws IOException {
        return LocalPairSource.prepare(source.getPath(), new File[]{new File(root, "files")}, 100, expected, access);
    }
    static void changed(Action action, File output, String name) throws Exception {
        try { action.run(); throw new AssertionError(name + " was accepted"); }
        catch (LocalPairSource.Changed expected) { check(!output.exists(), name + " left output"); }
    }
    static void check(boolean condition, String name) { if (!condition) throw new AssertionError(name); checks++; }
}
