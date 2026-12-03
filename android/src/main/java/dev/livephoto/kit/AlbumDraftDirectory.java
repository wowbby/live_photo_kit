package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;

/** An album read may write only inside the user-selected visit's private staging folder. */
final class AlbumDraftDirectory {
    interface FileSystem {
        boolean sameDirectory(File first, File second) throws IOException;
        boolean isDirectoryWithoutFollowingLinks(File directory) throws IOException;
    }

    static File validate(File files, File requested, FileSystem fs) throws IOException {
        if (!requested.isAbsolute() || !requested.getName().startsWith("album_image_"))
            throw new IOException("照片草稿目录无效");
        File session = requested.getParentFile();
        File drafts = session == null ? null : session.getParentFile();
        File exports = drafts == null ? null : drafts.getParentFile();
        File requestedFiles = exports == null ? null : exports.getParentFile();
        if (requestedFiles == null || !session.getName().startsWith("session_")
                || !drafts.getName().equals(".photo_kit_drafts") || !exports.getName().equals("exports")
                || !fs.sameDirectory(files, requestedFiles))
            throw new IOException("照片草稿目录无效");

        // Android exposes the same private files directory under multiple mount paths.
        // Check the managed descendants without following links, then use the caller's spelling.
        for (File directory : new File[]{exports, drafts, session, requested}) {
            if (!fs.isDirectoryWithoutFollowingLinks(directory)) throw new IOException("照片草稿目录无效");
        }
        return requested;
    }
}
