import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';
import { validateDeliveryPath } from './DraftSession';
import { LocalPairSource } from './LocalPairSource';
import { videoAudioFlag, videoRotation } from './VideoFile';

export interface LocalOutputOptions {
  sourcePath: string;
  outputPath: string;
  isVideo: boolean;
  imageQuality: number;
  videoQuality: string;
  maxBytes?: number;
  maxWidth?: number;
  maxHeight?: number;
}

type OutputMetadata = Map<string, number | boolean>;

function positive(value?: number): boolean {
  return value === null || value === undefined || (Number.isSafeInteger(value) && value > 0);
}

// The caller owns the source. Encode privately before publishing with move
// mode 1 (fail if occupied), including when two requests race for one path.
export async function prepareLocalMedia(context: common.UIAbilityContext, options: LocalOutputOptions): Promise<OutputMetadata> {
  if (!positive(options.maxBytes) || !positive(options.maxWidth) || !positive(options.maxHeight) ||
    !Number.isInteger(options.imageQuality) || options.imageQuality < 1 || options.imageQuality > 100 ||
    !['low', 'medium', 'high'].includes(options.videoQuality)) throw new Error('压缩参数无效。');
  const roots = [context.filesDir, context.cacheDir];
  const source = new LocalPairSource(options.sourcePath, roots);
  const output = options.outputPath;
  validateDeliveryPath(output, roots, options.isVideo, false);
  const folder = fs.mkdtempSync(output.slice(0, output.lastIndexOf('/')) + '/.encoding_XXXXXX');
  const temp = folder + (options.isVideo ? '/result.mp4' : '/result.jpg');
  try {
    const input = fs.openSync(source.path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
    let metadata: OutputMetadata;
    try {
      const info = fs.statSync(input.fd);
      if (info.ino !== source.info.ino || info.size !== source.info.size || !info.isFile()) throw new Error('媒体已变化。');
      const file = fs.openSync(temp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.NOFOLLOW);
      try {
        metadata = options.isVideo ? await encodeVideo(input.fd, file.fd, options) :
          await encodeJpeg(input.fd, file.fd, options);
        if (fs.statSync(file.fd).size <= 0) throw new Error('压缩文件为空。');
      } finally { fs.closeSync(file); }
    } finally { fs.closeSync(input); }
    validateDeliveryPath(output, roots, options.isVideo, false);
    fs.moveFileSync(temp, output, 1);
    return metadata;
  } finally {
    try { fs.rmdirSync(folder); } catch (_) { /* Session cleanup is the fallback. */ }
  }
}

async function orientation(source: image.ImageSource): Promise<number> {
  try {
    const raw = (await source.getImageProperty(image.PropertyKey.ORIENTATION)).trim().toLowerCase();
    if (/^[1-8]$/.test(raw)) return Number(raw);
    const names = ['top-left', 'top-right', 'bottom-right', 'bottom-left',
      'left-top', 'right-top', 'right-bottom', 'left-bottom'];
    return names.indexOf(raw) + 1;
  } catch (_) { return 1; }
}

async function encodeJpeg(input: number, output: number, options: LocalOutputOptions): Promise<OutputMetadata> {
  const source = image.createImageSource(input);
  try {
    const info = await source.getImageInfo();
    const width = info.size.width, height = info.size.height;
    if (!(width > 0 && height > 0)) throw new Error('图片尺寸无效。');
    const exif = await orientation(source);
    const limitW = exif >= 5 ? options.maxHeight : options.maxWidth;
    const limitH = exif >= 5 ? options.maxWidth : options.maxHeight;
    // Limit the decoded working bitmap for high-resolution camera originals.
    const scale = Math.min(1, (limitW || width) / width, (limitH || height) / height,
      Math.sqrt(16000000 / (width * height)));
    const pixels = await source.createPixelMap({ editable: true,
      desiredSize: { width: Math.max(1, Math.floor(width * scale)), height: Math.max(1, Math.floor(height * scale)) } });
    try {
      if ([2, 5, 7].includes(exif)) await pixels.flip(true, false);
      if (exif === 4) await pixels.flip(false, true);
      if (exif === 3) await pixels.rotate(180);
      if (exif === 6 || exif === 7) await pixels.rotate(90);
      if (exif === 5 || exif === 8) await pixels.rotate(270);
      let quality = options.imageQuality;
      for (let pass = 0; pass < 5; pass++) {
        if (pass) { await fs.truncate(output, 0); fs.lseek(output, 0); }
        const packer = image.createImagePacker();
        try { await packer.packToFile(pixels, output, { format: 'image/jpeg', quality }); }
        finally { await packer.release(); }
        const bytes = fs.statSync(output).size;
        if (!options.maxBytes || bytes <= options.maxBytes || pass === 4) break;
        if (quality > 52 && pass < 2) {
          quality = Math.max(52, Math.floor(quality * Math.min(.8, options.maxBytes / bytes)));
        } else {
          const side = Math.max(.25, Math.min(.85, Math.sqrt(options.maxBytes / bytes) * .9));
          const size = (await pixels.getImageInfo()).size;
          if (Math.min(size.width, size.height) * side < 1) break;
          await pixels.scale(side, side);
        }
      }
      const result = (await pixels.getImageInfo()).size;
      return new Map<string, number | boolean>([['width', result.width], ['height', result.height]]);
    } finally { await pixels.release(); }
  } finally { await source.release(); }
}

async function videoInfo(fd: number): Promise<media.AVMetadata> {
  fs.lseek(fd, 0);
  const extractor = await media.createAVMetadataExtractor();
  try {
    extractor.fdSrc = { fd, offset: 0, length: fs.statSync(fd).size };
    const info = await extractor.fetchMetadata();
    if (!(Number(info.duration) > 0 && Number(info.videoWidth) > 0 && Number(info.videoHeight) > 0)) {
      throw new Error('视频尺寸或时长无效。');
    }
    return info;
  } finally { await extractor.release(); }
}

function displayRatio(info: media.AVMetadata): number {
  const ratio = Number(info.videoWidth) / Number(info.videoHeight);
  return (videoRotation(info.videoOrientation) || 0) % 180 === 90 ? 1 / ratio : ratio;
}

function videoConfig(info: media.AVMetadata, quality: string, budget: number): media.AVTranscoderConfig {
  const width = Number(info.videoWidth), height = Number(info.videoHeight);
  const audio = videoAudioFlag(info.hasAudio) !== false;
  const audioRate = quality === 'low' || budget < 500000 ? 64000 : 128000;
  const rate = Math.max(100000, Math.min(quality === 'high' ? 4000000 : quality === 'low' ? 700000 : 1800000,
    Math.floor(budget) - (audio ? audioRate : 0)));
  const longest = rate <= 700000 ? 640 : rate <= 1800000 ? 1280 : 1920;
  const scale = Math.min(1, Math.max(longest / Math.max(width, height), 240 / Math.min(width, height)));
  const config: media.AVTranscoderConfig = {
    fileFormat: media.ContainerFormatType.CFT_MPEG_4,
    videoCodec: media.CodecMimeType.VIDEO_AVC,
    videoBitrate: rate
  };
  if (audio) {
    config.audioCodec = media.CodecMimeType.AUDIO_AAC;
    config.audioBitrate = audioRate;
  }
  if (scale < 1 && width * scale <= 3840 && height * scale <= 2160) {
    config.videoFrameWidth = Math.round(width * scale / 2) * 2;
    config.videoFrameHeight = Math.round(height * scale / 2) * 2;
  }
  return config;
}

async function transcode(input: number, output: number, config: media.AVTranscoderConfig, duration: number): Promise<void> {
  const encoder = await media.createAVTranscoder();
  let completed = false;
  let timeout = -1;
  try {
    const done = new Promise<boolean>((resolve) => {
      encoder.on('complete', () => resolve(true));
      encoder.on('error', () => resolve(false));
      timeout = setTimeout(() => resolve(false), Math.max(60000, duration * 5));
    });
    fs.lseek(input, 0);
    encoder.fdSrc = { fd: input, offset: 0, length: fs.statSync(input).size };
    encoder.fdDst = output;
    await encoder.prepare(config);
    await encoder.start();
    completed = await done;
    if (!completed) throw new Error('视频压缩失败，请重试。');
  } finally {
    clearTimeout(timeout);
    if (!completed) {
      try { await encoder.cancel(); } catch (_) { /* prepare may have failed. */ }
    }
    await encoder.release();
  }
}

async function encodeVideo(input: number, output: number, options: LocalOutputOptions): Promise<OutputMetadata> {
  const original = await videoInfo(input);
  const duration = Number(original.duration);
  const budget = options.maxBytes ? options.maxBytes * 8000 / duration * .88 : Number.MAX_SAFE_INTEGER;
  const config = videoConfig(original, options.videoQuality, budget);
  await transcode(input, output, config, duration);
  const bytes = fs.statSync(output).size;
  if (options.maxBytes && bytes > options.maxBytes && (config.videoBitrate || 0) > 100000) {
    const reduced = videoConfig(original, options.videoQuality, (config.videoBitrate || 0) * options.maxBytes / bytes * .82);
    await fs.truncate(output, 0);
    fs.lseek(output, 0);
    await transcode(input, output, reduced, duration);
  }
  const result = await videoInfo(output);
  const audio = videoAudioFlag(original.hasAudio);
  const outputAudio = videoAudioFlag(result.hasAudio);
  if ((audio !== undefined && audio !== outputAudio) || Math.abs(displayRatio(result) / displayRatio(original) - 1) > .01 ||
    Math.abs(Number(result.duration) - duration) > Math.max(250, duration * .01)) throw new Error('压缩后的视频不完整。');
  return new Map<string, number | boolean>([['width', Number(result.videoWidth)], ['height', Number(result.videoHeight)],
    ['durationMs', Number(result.duration)], ['rotationDegrees', videoRotation(result.videoOrientation) || 0],
    ['hasAudio', outputAudio === true]]);
}
