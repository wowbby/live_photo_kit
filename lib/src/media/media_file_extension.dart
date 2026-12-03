/// Canonical extension for a delivery file with this container MIME type.
String? mediaFileExtension(String mime) => switch (mime) {
      'image/jpeg' => 'jpg',
      'image/png' => 'png',
      'image/gif' => 'gif',
      'image/heic' => 'heic',
      'image/heif' => 'heif',
      'image/avif' => 'avif',
      'image/webp' => 'webp',
      'video/mp4' => 'mp4',
      'video/quicktime' => 'mov',
      'video/webm' => 'webm',
      'video/x-matroska' => 'mkv',
      'video/3gpp' => '3gp',
      'video/3gpp2' => '3g2',
      'video/mpeg' => 'mpeg',
      'video/mp2t' => 'ts',
      _ => null
    };
