package dev.livephoto.kit

import androidx.core.content.FileProvider

/** A distinct manifest class prevents merging with the host application's provider. */
class LivePhotoKitFileProvider : FileProvider()
