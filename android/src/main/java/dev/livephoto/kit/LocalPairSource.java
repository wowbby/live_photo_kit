package dev.livephoto.kit;

import java.io.*;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.*;

/** Only explicitly supplied app-private roots are accepted; descendants cannot be links. */
final class LocalPairSource {
    static final class Invalid extends IOException {
        Invalid(String message) { super(message); }
    }
    static final class Capacity extends IOException {
        Capacity() { super("本地预览缓存超过容量限制"); }
    }
    static final class Changed extends IOException {
        Changed() { super("导入期间源文件发生变化或完整性不符"); }
    }
    static final class Identity {
        final long device, inode, size, modified;
        final boolean regular, directory;
        Identity(long device, long inode, long size, long modified, boolean regular, boolean directory) {
            this.device = device; this.inode = inode; this.size = size; this.modified = modified;
            this.regular = regular; this.directory = directory;
        }
        boolean sameNode(Identity other) {
            return other != null && device == other.device && inode == other.inode
                && regular == other.regular && directory == other.directory;
        }
        boolean unchanged(Identity other) {
            return sameNode(other) && size == other.size && modified == other.modified;
        }
    }
    interface Opened extends AutoCloseable {
        InputStream stream();
        Identity identity() throws IOException;
        void close() throws IOException;
    }
    interface Access {
        Identity lstat(File path) throws IOException;
        Opened openNoFollow(File path) throws IOException;
    }
    static final class Expected {
        final Long bytes;
        final String hash;
        Expected(Object bytes, Object hash) {
            if (bytes != null && (!(bytes instanceof Integer || bytes instanceof Long)
                    || ((Number) bytes).longValue() <= 0)) {
                throw new IllegalArgumentException("expectedBytes 必须是正整数");
            }
            if (hash != null && (!(hash instanceof String) || !((String) hash).matches("[0-9a-fA-F]{64}"))) {
                throw new IllegalArgumentException("expectedSha256 必须是 64 位十六进制字符串");
            }
            this.bytes = bytes == null ? null : ((Number) bytes).longValue();
            this.hash = hash == null ? null : ((String) hash).toLowerCase(Locale.ROOT);
        }
    }
    static final class Snapshot {
        final File file;
        final Identity identity;
        final LinkedHashMap<File, Identity> parents;
        final Expected expected;
        final Access access;
        Snapshot(File file, Identity identity, LinkedHashMap<File, Identity> parents, Expected expected, Access access) {
            this.file = file; this.identity = identity; this.parents = parents; this.expected = expected; this.access = access;
        }
        long bytes() { return identity.size; }
        // Android's public API has no openat directory walk. Recheck every directory
        // identity around open/copy and compare fstat against the captured source.
        // This detects normal replacements, but is not isolation from a hostile
        // same-UID process repeatedly swapping/restoring an entire directory tree.
        private void verifyPath() throws IOException {
            try {
                for (Map.Entry<File, Identity> parent : parents.entrySet()) {
                    if (!parent.getValue().sameNode(access.lstat(parent.getKey()))) throw new Changed();
                }
                if (!identity.unchanged(access.lstat(file))) throw new Changed();
            } catch (Changed error) { throw error; }
            catch (IOException error) { Changed changed = new Changed(); changed.initCause(error); throw changed; }
        }
        Opened openVerified() throws IOException {
            verifyPath();
            Opened opened = openSource();
            try {
                if (!identity.unchanged(opened.identity())) throw new Changed();
                verifyPath();
                return opened;
            } catch (IOException error) {
                opened.close();
                throw error;
            }
        }
        private Opened openSource() throws IOException {
            try { return access.openNoFollow(file); }
            catch (IOException error) { Changed changed = new Changed(); changed.initCause(error); throw changed; }
        }
        private int readSource(Opened opened, byte[] buffer) throws IOException {
            try { return opened.stream().read(buffer); }
            catch (IOException error) { Changed changed = new Changed(); changed.initCause(error); throw changed; }
        }
        void copyTo(File destination) throws IOException {
            boolean success = false;
            try {
                try (Opened opened = openVerified()) {
                    MessageDigest digest;
                    try { digest = MessageDigest.getInstance("SHA-256"); }
                    catch (NoSuchAlgorithmException impossible) { throw new AssertionError(impossible); }
                    long copied = 0;
                    try (OutputStream output = new FileOutputStream(destination)) {
                        byte[] buffer = new byte[64 * 1024];
                        int count;
                        while ((count = readSource(opened, buffer)) != -1) {
                            if (count == 0) continue;
                            if (count > identity.size - copied) throw new Changed();
                            output.write(buffer, 0, count);
                            digest.update(buffer, 0, count);
                            copied += count;
                        }
                    }
                    if (copied != identity.size || !identity.unchanged(opened.identity())) throw new Changed();
                    verifyPath();
                    StringBuilder actual = new StringBuilder(64);
                    for (byte value : digest.digest()) actual.append(String.format(Locale.ROOT, "%02x", value & 255));
                    if (expected.hash != null && !expected.hash.equals(actual.toString())) throw new Changed();
                    success = true;
                }
            } finally { if (!success && destination.exists()) destination.delete(); }
        }
    }
    static Snapshot prepare(String path, File[] roots, long maxBytes, Expected expected, Access access) throws IOException {
        // Roots were normalized once by allowedRoots. Never follow a new root link.
        for (File root : roots) {
            if (!root.getAbsoluteFile().equals(root.getCanonicalFile())) throw new Changed();
        }
        File file = resolve(path, roots);
        File root = null;
        for (File candidate : roots) {
            File canonical = candidate.getCanonicalFile();
            if (!candidate.getAbsoluteFile().equals(canonical)) throw new Changed();
            if (file.getPath().startsWith(canonical.getPath() + File.separator)) { root = canonical; break; }
        }
        if (root == null) throw new Invalid("源文件不在允许目录");
        LinkedHashMap<File, Identity> parents = new LinkedHashMap<>();
        File current = root;
        Identity rootIdentity = initialStat(access, current);
        if (!rootIdentity.directory) throw new Invalid("导入根目录无效");
        parents.put(current, rootIdentity);
        String relative = file.getPath().substring(root.getPath().length() + 1);
        String[] parts = relative.split(File.separator);
        for (int i = 0; i < parts.length - 1; i++) {
            current = new File(current, parts[i]);
            Identity identity = initialStat(access, current);
            if (!identity.directory) throw new Invalid("导入目录不得包含链接");
            parents.put(current, identity);
        }
        Identity identity = initialStat(access, file);
        if (!identity.regular) throw new Invalid("导入路径必须为普通文件");
        if (identity.size <= 0) throw new Changed();
        if (identity.size > maxBytes) throw new Capacity();
        if (expected.bytes != null && expected.bytes != identity.size) throw new Changed();
        Snapshot result = new Snapshot(file, identity, parents, expected, access);
        result.verifyPath();
        return result;
    }
    private static Identity initialStat(Access access, File path) throws IOException {
        try { return access.lstat(path); }
        catch (IOException error) { Changed changed = new Changed(); changed.initCause(error); throw changed; }
    }
    static String resolveDataAlias(String path, File dataDirectory) throws IOException {
        if (path == null) return null;
        String prefix = dataDirectory.getAbsolutePath() + File.separator;
        return path.startsWith(prefix)
            ? new File(dataDirectory.getCanonicalFile(), path.substring(prefix.length())).getPath() : path;
    }
    /** Only the OS-provided data directory itself may be an alias. */
    static File[] allowedRoots(File dataDirectory, File... directories) throws IOException {
        File dataRoot = dataDirectory.getCanonicalFile();
        List<File> allowed = new ArrayList<>();
        for (File directory : directories) {
            String relative = null;
            for (File alias : new File[]{dataDirectory.getAbsoluteFile(), dataRoot}) {
                String prefix = alias.getPath() + File.separator;
                if (directory.getAbsolutePath().startsWith(prefix)) {
                    relative = directory.getAbsolutePath().substring(prefix.length()); break;
                }
            }
            if (relative == null) throw new IOException("应用目录不在系统数据根目录内");
            File current = dataRoot;
            boolean valid = true;
            for (String component : relative.split(File.separator, -1)) {
                if (component.isEmpty() || component.equals(".") || component.equals("..")) { valid = false; break; }
                current = new File(current, component);
                if (!current.equals(current.getCanonicalFile())) { valid = false; break; }
            }
            if (valid) allowed.add(current);
        }
        return allowed.toArray(new File[0]);
    }
    static File validate(String path, File root, long maxBytes) throws IOException {
        return validate(path, new File[]{root}, maxBytes);
    }
    static File validate(String path, File[] roots, long maxBytes) throws IOException {
        File file = resolve(path, roots);
        if (!file.exists() || file.length() <= 0 && file.isFile()) throw new Changed();
        if (!file.isFile()) throw new Invalid("导入路径必须为普通文件");
        if (file.length() > maxBytes) throw new Capacity();
        return file;
    }
    private static File resolve(String path, File[] roots) throws IOException {
        if (path == null || path.indexOf('\0') >= 0 || !new File(path).isAbsolute()) throw new Invalid("需要本地绝对路径");
        for (File suppliedRoot : roots) {
            File root = suppliedRoot.getCanonicalFile();
            for (File alias : new File[]{suppliedRoot.getAbsoluteFile(), root}) {
                String prefix = alias.getPath() + File.separator;
                if (!path.startsWith(prefix)) continue;
                File current = root;
                for (String component : path.substring(prefix.length()).split(File.separator, -1)) {
                    if (component.isEmpty() || component.equals(".") || component.equals("..")) throw new Invalid("导入路径无效");
                    current = new File(current, component);
                    if (!current.equals(current.getCanonicalFile())) throw new Invalid("导入路径不得包含链接");
                }
                return current;
            }
        }
        throw new Invalid("导入文件必须位于 files/cache/no_backup/app_flutter 目录");
    }
}
