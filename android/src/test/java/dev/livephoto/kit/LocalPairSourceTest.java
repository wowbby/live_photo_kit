package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;

public final class LocalPairSourceTest {
    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("pair-source").toFile();
        try {
            File home = new File(root, "app");
            File documents = new File(home, "app_flutter/downloads");
            if (!documents.mkdirs()) throw new AssertionError("fixture");
            File image = new File(documents, "image.jpg");
            Files.write(image.toPath(), new byte[]{1, 2});
            if (!LocalPairSource.validate(image.getPath(), home, 10).equals(image.getCanonicalFile())) {
                throw new AssertionError("standard Flutter Documents rejected");
            }
            try { LocalPairSource.validate(image.getPath(), home, 1); throw new AssertionError("oversize accepted"); }
            catch (LocalPairSource.Capacity expected) { }
            rejected("relative.jpg", home, 10);
            rejected(documents.getPath(), home, 10);
            for (String missing : new String[]{documents.getPath() + "/missing", documents.getPath() + "/missing-parent/image"}) {
                try { LocalPairSource.validate(missing, home, 10); throw new AssertionError("missing accepted"); }
                catch (LocalPairSource.Changed expected) { }
            }
            File empty = new File(documents, "empty"); Files.write(empty.toPath(), new byte[0]);
            try { LocalPairSource.validate(empty.getPath(), home, 10); throw new AssertionError("empty accepted"); }
            catch (LocalPairSource.Changed expected) { }
            File outside = new File(root, "app-other.jpg");
            Files.write(outside.toPath(), new byte[]{1});
            rejected(outside.getPath(), home, 10);
            File link = new File(documents, "link.jpg");
            Files.createSymbolicLink(link.toPath(), image.toPath());
            rejected(link.getPath(), home, 10);
            File escape = new File(home, "escape");
            Files.createSymbolicLink(escape.toPath(), root.toPath());
            rejected(new File(escape, outside.getName()).getPath(), home, 10);
            File internalAlias = new File(home, "alias");
            Files.createSymbolicLink(internalAlias.toPath(), documents.toPath());
            rejected(new File(internalAlias, image.getName()).getPath(), home, 10);
            File files = new File(home, "files"); files.mkdirs();
            File privateFile = new File(files, "ok"); Files.write(privateFile.toPath(), new byte[]{1});
            File[] allowed = LocalPairSource.allowedRoots(home, files, new File(home, "cache"),
                new File(home, "no_backup"), new File(home, "app_flutter"));
            LocalPairSource.validate(LocalPairSource.resolveDataAlias(image.getPath(), home), allowed, 10);
            LocalPairSource.validate(LocalPairSource.resolveDataAlias(privateFile.getPath(), home), allowed, 10);
            File database = new File(home, "databases"); database.mkdirs();
            File secret = new File(database, "private"); Files.write(secret.toPath(), new byte[]{1});
            try { LocalPairSource.validate(secret.getPath(), allowed, 10); throw new AssertionError("whole app data root accepted"); }
            catch (LocalPairSource.Invalid expected) { }
            File aliasRoot = new File(root, "system-data-alias"); Files.createSymbolicLink(aliasRoot.toPath(), home.toPath());
            File aliasFiles = new File(aliasRoot, "files");
            LocalPairSource.validate(LocalPairSource.resolveDataAlias(new File(aliasFiles, "ok").getPath(), aliasRoot), LocalPairSource.allowedRoots(aliasRoot, aliasFiles), 10);
            File linkedRoot = new File(home, "linked-files"); Files.createSymbolicLink(linkedRoot.toPath(), files.toPath());
            if (LocalPairSource.allowedRoots(home, linkedRoot).length != 0) throw new AssertionError("root descendant symlink accepted");
            System.out.println("Local pair source: 16 path/allowed-root/error checks passed");
        } finally {
            try (java.util.stream.Stream<java.nio.file.Path> paths = Files.walk(root.toPath())) {
                paths.sorted(java.util.Comparator.reverseOrder()).forEach(path -> {
                    try { Files.delete(path); } catch (IOException error) { throw new RuntimeException(error); }
                });
            }
        }
    }

    private static void rejected(String path, File home, long max) throws Exception {
        try { LocalPairSource.validate(path, home, max); }
        catch (LocalPairSource.Invalid expected) { return; }
        throw new AssertionError("accepted invalid source: " + path);
    }
}
