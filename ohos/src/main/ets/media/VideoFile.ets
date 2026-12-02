import fs from '@ohos.file.fs';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';

export function videoAudioFlag(value?: string): boolean | undefined {
  const flag = value?.toLowerCase();
  if (flag === 'yes' || flag === 'true' || flag === '1') return true;
  if (flag === 'no' || flag === 'false' || flag === '0') return false;
  return undefined;
}

export function videoRotation(value?: string): number | undefined {
  if (!value?.trim()) return undefined;
  const degrees = Number(value);
  return [0, 90, 180, 270].includes(degrees) ? degrees : undefined;
}

// Decode a real frame from the finalized file. Keep file descriptors open for
// the lifetime of the native generator and use a bounded JPEG for the UI.
export async function writeVideoCover(videoPath: string, imagePath: string): Promise<void> {
  const file = await fs.open(videoPath, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
  try {
    const generator = await media.createAVImageGenerator();
    try {
      generator.fdSrc = { fd: file.fd, offset: 0, length: (await fs.stat(file.fd)).size };
      const pixels = await generator.fetchFrameByTime(0, media.AVImageQueryOptions.AV_IMAGE_QUERY_NEXT_SYNC, { width: 640 });
      try {
        const packer = image.createImagePacker();
        try {
          const target = await fs.open(imagePath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW);
          try { await packer.packToFile(pixels, target.fd, { format: 'image/jpeg', quality: 85 }); }
          finally { await fs.close(target); }
        } finally { await packer.release(); }
      } finally { await pixels.release(); }
    } finally { await generator.release(); }
  } finally { await fs.close(file); }
}
