package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

public final class AlbumDraftDirectoryTest {
    private static final AlbumDraftDirectory.FileSystem FS = new AlbumDraftDirectory.FileSystem() {
        public boolean sameDirectory(File a, File b) throws IOException {
            return Files.isSameFile(a.toPath(), b.toPath());
        }
        public boolean isDirectoryWithoutFollowingLinks(File dir) {
            return Files.isDirectory(dir.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS);
        }
    };
    public static void main(String[] args) throws Exception {
        Path fixture = Files.createTempDirectory("album-draft").toRealPath();
        try {
            Path files = Files.createDirectory(fixture.resolve("files"));
            Path alias = Files.createSymbolicLink(fixture.resolve("framework-files"), files);
            String child = "exports/.photo_kit_drafts/session_123/album_image_456";
            Path dir = Files.createDirectories(files.resolve(child));
            File created = AlbumDraftDirectory.validate(alias.toFile(), alias.resolve(child).toFile(), FS);
            if (!Files.isSameFile(dir, created.toPath())) throw new AssertionError("framework files alias");
            AlbumDraftDirectory.validate(alias.toFile(), dir.toFile(), FS);
            Files.createDirectory(dir.getParent().resolve("unexpected"));
            reject(files, dir.getParent().resolve("unexpected"));
            reject(files, Files.createDirectories(fixture.resolve(child)));
            Path link = Files.createSymbolicLink(dir.getParent().resolve("album_image_link"), dir);
            reject(files, link);
            Path otherSession = Files.createSymbolicLink(dir.getParent().resolveSibling("session_link"), dir.getParent());
            reject(files, otherSession.resolve(dir.getFileName()));
            reject(files, dir.resolve("../album_image_456"));
            System.out.println("Album drafts: scoped, aliased and invalid paths passed");
        } finally {
            try (java.util.stream.Stream<Path> paths = Files.walk(fixture)) {
                for (Path p : paths.sorted(java.util.Comparator.reverseOrder()).toArray(Path[]::new)) Files.delete(p);
            }
        }
    }
    private static void reject(Path files, Path dir) throws IOException {
        try { AlbumDraftDirectory.validate(files.toFile(), dir.toFile(), FS); }
        catch (IOException expected) { return; }
        throw new AssertionError("unmanaged destination accepted");
    }
}
