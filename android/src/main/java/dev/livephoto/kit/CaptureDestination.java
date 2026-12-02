package dev.livephoto.kit;

import java.io.File;
import java.io.IOException;
import java.util.Locale;

/** A camera must only create a new file in a Flutter-owned draft session. */
final class CaptureDestination {
    static File validate(String path, File dataDirectory) throws IOException {
        return validate(path, dataDirectory, false);
    }

    static File validateVideo(String path, File dataDirectory) throws IOException {
        return validate(path, dataDirectory, true);
    }

    private static File validate(String path, File dataDirectory, boolean video) throws IOException {
        if (path == null || !new File(path).isAbsolute()) throw new IOException("拍摄目标需要绝对路径");
        File requested = new File(path);
        File root = dataDirectory.getCanonicalFile();
        String prefix = dataDirectory.getAbsolutePath() + File.separator;
        if (!path.startsWith(prefix)) prefix = root.getPath() + File.separator;
        if (!path.startsWith(prefix)) throw new IOException("拍摄目标必须位于应用私有目录");
        String relative = path.substring(prefix.length());
        File checked = root;
        String[] components = relative.split("/", -1);
        for (String component : components) {
            if (component.isEmpty() || component.equals(".") || component.equals("..")) throw new IOException("拍摄目标路径无效");
            checked = new File(checked, component);
            if (!checked.equals(checked.getCanonicalFile())) throw new IOException("拍摄目标不能包含链接");
        }
        File parent = checked.getParentFile();
        File drafts = parent == null ? null : parent.getParentFile();
        String lower = checked.getName().toLowerCase(Locale.ROOT);
        if (drafts == null || !drafts.getName().equals(".photo_kit_drafts")
                || !parent.getName().startsWith("session_") || !parent.isDirectory()
                || !(video ? lower.endsWith(".mp4") : lower.endsWith(".jpg") || lower.endsWith(".jpeg")) || checked.exists()
                || containsName(parent, checked.getName())) {
            throw new IOException("拍摄目标必须是受管理草稿中尚不存在的媒体文件");
        }
        File marker = new File(parent, ".owner.json");
        if (!marker.equals(marker.getCanonicalFile()) || !marker.isFile() || marker.length() == 0 || marker.length() > 4096) {
            throw new IOException("拍摄目标草稿归属标记不可用");
        }
        return checked;
    }

    // File.exists follows links; a dangling link still occupies a directory entry.
    private static boolean containsName(File directory, String name) throws IOException {
        String[] names = directory.list();
        if (names == null) throw new IOException("拍摄目标目录不可读");
        for (String entry : names) if (entry.equals(name)) return true;
        return false;
    }
}
