package dev.livephoto.kit

import android.system.Os
import android.os.Build
import android.system.OsConstants
import android.system.StructStat
import java.io.File
import java.io.FileInputStream
import java.io.IOException

/** lstat rejects links; fstat binds validation to the actual opened descriptor. */
internal class AndroidLocalPairAccess : LocalPairSource.Access {
    private fun identity(stat: StructStat) = LocalPairSource.Identity(
        stat.st_dev, stat.st_ino, stat.st_size,
        if (Build.VERSION.SDK_INT >= 27) stat.st_mtim.tv_sec * 1_000_000_000L + stat.st_mtim.tv_nsec else stat.st_mtime,
        OsConstants.S_ISREG(stat.st_mode), OsConstants.S_ISDIR(stat.st_mode))

    override fun lstat(path: File): LocalPairSource.Identity = try {
        identity(Os.lstat(path.path))
    } catch (error: android.system.ErrnoException) { throw IOException(error) }

    override fun openNoFollow(path: File): LocalPairSource.Opened {
        val fd = try { Os.open(path.path, OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK, 0) }
        catch (error: android.system.ErrnoException) { throw LocalPairSource.Changed().apply { initCause(error) } }
        val input = FileInputStream(fd)
        return object : LocalPairSource.Opened {
            override fun stream() = input
            override fun identity(): LocalPairSource.Identity = try { identity(Os.fstat(fd)) }
                catch (error: android.system.ErrnoException) { throw IOException(error) }
            override fun close() {
                try { input.close() } finally {
                    // Some Android releases treat FileInputStream(FileDescriptor) as non-owning.
                    if (fd.valid()) try { Os.close(fd) } catch (error: android.system.ErrnoException) { throw IOException(error) }
                }
            }
        }
    }
}
