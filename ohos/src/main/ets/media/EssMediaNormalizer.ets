import common from '@ohos.app.ability.common';
import deviceInfo from '@ohos.deviceInfo';
import fs from '@ohos.file.fs';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';
import { videoAudioFlag, videoRotation } from './VideoFile';

class Conversion {
  cancelled: boolean = false;
  stop?: () => void;

  check(): void {
    if (this.cancelled) throw new Error('媒体转换已取消。');
  }
  cancel(): void {
    this.cancelled = true;
    this.stop?.();
  }
}

async function videoMetadata(fd: number, size: number): Promise<media.AVMetadata> {
  const extractor = await media.createAVMetadataExtractor();
  try {
    extractor.fdSrc = { fd, offset: 0, length: size };
    const info = await extractor.fetchMetadata();
    if (!(Number(info.duration) > 0 && Number(info.videoWidth) > 0 && Number(info.videoHeight) > 0)) {
      throw new Error('无法读取视频轨道。');
    }
    return info;
  } finally { await extractor.release(); }
}

function compatibleTracks(tracks: media.MediaDescription[]): boolean {
  let video = false;
  for (const track of tracks) {
    const mime = track[media.MediaDescriptionKey.MD_KEY_CODEC_MIME];
    const type = track[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE];
    if (type === media.MediaType.MEDIA_TYPE_VID) {
      if (mime !== media.CodecMimeType.VIDEO_AVC) return false;
      video = true;
    } else if (type === media.MediaType.MEDIA_TYPE_AUD) {
      if (mime !== media.CodecMimeType.AUDIO_AAC) return false;
    } else if (type === undefined || type === media.MediaType.MEDIA_TYPE_UNSUPPORTED) {
      return false;
    }
  }
  return video;
}

// Older metadata extractors do not expose codecs. Preparing a player on an
// offscreen surface obtains the system track descriptions without playing media.
async function probeTracks(fd: number, size: number, job: Conversion): Promise<boolean> {
  const player = await media.createAVPlayer();
  let receiver: image.ImageReceiver | undefined;
  let timer = -1;
  try {
    job.check();
    receiver = image.createImageReceiver({ width: 16, height: 16 }, image.ImageFormat.JPEG, 1);
    const surface = await receiver.getReceivingSurfaceId();
    const ready = new Promise<boolean>((resolve) => {
      job.stop = (): void => resolve(false);
      timer = setTimeout(() => resolve(false), 5000);
      player.on('error', () => resolve(false));
      player.on('stateChange', (state: media.AVPlayerState): void => {
        if (state === 'initialized' && !job.cancelled) {
          try {
            player.surfaceId = surface;
            player.prepare().catch(() => resolve(false));
          } catch (_) { resolve(false); }
        } else if (state === 'prepared') resolve(true);
        else if (state === 'error' || state === 'released') resolve(false);
      });
    });
    job.check();
    player.fdSrc = { fd, offset: 0, length: size };
    return await ready && compatibleTracks(await player.getTrackDescription());
  } catch (_) {
    return false;
  } finally {
    job.stop = undefined;
    clearTimeout(timer);
    try { await player.release(); } finally { await receiver?.release(); }
  }
}

async function mp4Header(fd: number): Promise<boolean> {
  const bytes = new Uint8Array(12);
  if ((await fs.read(fd, bytes.buffer)) !== bytes.length) return false;
  const type = String.fromCharCode(...bytes.slice(4, 8));
  const brand = String.fromCharCode(...bytes.slice(8, 12));
  return type === 'ftyp' && /^(isom|iso[2-9]|mp4[12]|avc1|M4V )$/.test(brand);
}

async function transcode(fd: number, size: number, target: number, job: Conversion): Promise<void> {
  const encoder = await media.createAVTranscoder();
  let completed = false;
  try {
    const done = new Promise<boolean>((resolve) => {
      job.stop = (): void => resolve(false);
      encoder.on('complete', () => resolve(true));
      encoder.on('error', () => resolve(false));
    });
    job.check();
    encoder.fdSrc = { fd, offset: 0, length: size };
    encoder.fdDst = target;
    await encoder.prepare({ fileFormat: media.ContainerFormatType.CFT_MPEG_4,
      videoCodec: media.CodecMimeType.VIDEO_AVC, audioCodec: media.CodecMimeType.AUDIO_AAC });
    job.check();
    await encoder.start();
    completed = await done;
    job.check();
    if (!completed) throw new Error('无法转换为可播放的 MP4。');
  } finally {
    job.stop = undefined;
    if (!completed) {
      try { await encoder.cancel(); } catch (_) { /* May still be unprepared. */ }
    }
    await encoder.release();
  }
}

export class EssMediaNormalizer {
  private context: common.UIAbilityContext;
  private jobs: Map<string, Conversion> = new Map<string, Conversion>();

  constructor(context: common.UIAbilityContext) { this.context = context; }
  cancel(id: string): void { this.jobs.get(id)?.cancel(); }
  dispose(): void { for (const job of this.jobs.values()) job.cancel(); }

  private validateOutput(path: string, extension: string): void {
    const at = path.lastIndexOf('/');
    const folder = path.slice(0, at);
    const parent = folder.slice(0, folder.lastIndexOf('/'));
    const app = this.context.getApplicationContext();
    if (![app.cacheDir, app.tempDir, this.context.cacheDir, this.context.tempDir].includes(parent) ||
      !/^ess_media_[a-zA-Z0-9_-]+$/.test(folder.slice(parent.length + 1)) ||
      !/^[a-zA-Z0-9_.-]+$/.test(path.slice(at + 1)) || !path.endsWith(extension) ||
      !fs.lstatSync(folder).isDirectory() || fs.accessSync(path)) throw new Error('无效的转换目标。');
  }

  async normalize(id: string, role: string, source: string, output: string): Promise<string> {
    if (!id || this.jobs.has(id) || (role !== 'image' && role !== 'video')) throw new Error('无效的转换请求。');
    this.validateOutput(output, role === 'image' ? '.jpg' : '.mp4');
    const job = new Conversion();
    this.jobs.set(id, job);
    try {
      const input = await fs.open(source, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
      try {
        const outcome = role === 'image' ? await this.image(input.fd, output, job) :
          await this.video(input.fd, output, job);
        job.check();
        return outcome;
      } finally { await fs.close(input); }
    } finally { this.jobs.delete(id); }
  }

  private async image(fd: number, output: string, job: Conversion): Promise<string> {
    // Check the end marker on the fresh descriptor before lending it to the decoder.
    // Some motion JPEGs carry an entire movie after the image.
    const size = (await fs.stat(fd)).size;
    const tail = new Uint8Array(2);
    const standalone = size >= 2 && (await fs.read(fd, tail.buffer, { offset: size - 2 })) === 2 &&
      tail[0] === 0xff && tail[1] === 0xd9;
    fs.lseek(fd, 0);
    const source = image.createImageSource(fd);
    try {
      const info = await source.getImageInfo();
      job.check();
      if (info.mimeType === 'image/jpeg' && standalone) return 'original';
      const target = await fs.open(output, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW);
      try {
        const packer = image.createImagePacker();
        try {
          job.check();
          await packer.packToFile(source, target.fd,
            { format: 'image/jpeg', quality: 92, needsPackProperties: true });
        } finally { await packer.release(); }
      } finally { await fs.close(target); }
      job.check();
      const encoded = image.createImageSource(output);
      try {
        const result = await encoded.getImageInfo();
        if (result.mimeType !== 'image/jpeg' || !(result.size.width > 0 && result.size.height > 0)) {
          throw new Error('无法生成 JPEG 图片。');
        }
      } finally { await encoded.release(); }
      return 'converted';
    } finally { await source.release(); }
  }

  private async video(fd: number, output: string, job: Conversion): Promise<string> {
    const size = (await fs.stat(fd)).size;
    const mp4 = await mp4Header(fd);
    const original = await videoMetadata(fd, size);
    job.check();
    if (mp4 && (deviceInfo.sdkApiVersion >= 20 && original.tracks?.length ?
      compatibleTracks(original.tracks) : await probeTracks(fd, size, job))) return 'original';
    job.check();
    const target = await fs.open(output, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
    try { await transcode(fd, size, target.fd, job); } finally { await fs.close(target); }
    job.check();
    const result = await fs.open(output, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
    try {
      if (!await mp4Header(result.fd)) throw new Error('无法生成 MP4 视频。');
      const encoded = await videoMetadata(result.fd, (await fs.stat(result.fd)).size);
      const sourceAudio = videoAudioFlag(original.hasAudio);
      if ((sourceAudio !== undefined && videoAudioFlag(encoded.hasAudio) !== sourceAudio) ||
        (deviceInfo.sdkApiVersion >= 20 && encoded.tracks?.length && !compatibleTracks(encoded.tracks)) ||
        Math.abs(Number(original.duration) - Number(encoded.duration)) > Math.max(250, Number(original.duration) * .01) ||
        Math.abs(displayRatio(encoded) / displayRatio(original) - 1) > .01) throw new Error('视频转换结果不完整。');
    } finally { await fs.close(result); }
    return 'converted';
  }
}

function displayRatio(info: media.AVMetadata): number {
  const rotated = (videoRotation(info.videoOrientation) || 0) % 180 === 90;
  const width = Number(info.videoWidth), height = Number(info.videoHeight);
  return rotated ? height / width : width / height;
}
