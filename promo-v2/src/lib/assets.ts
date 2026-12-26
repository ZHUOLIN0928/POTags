import {staticFile} from 'remotion';

export const DEFAULT_MEDIA_BASE = 'media';

export const CLIPS = {
  heroGrid: 'v2-01-hero-grid.mp4',
  searchNeon: 'v2-02-search-neon.mp4',
  searchMountain: 'v2-03-search-mountain.mp4',
  searchCoffee: 'v2-04-search-coffee.mp4',
  searchCat: 'v2-05-search-cat.mp4',
  detailTags: 'v2-06-detail-tags.mp4',
  videoPlayback: 'v2-07-video-playback.mp4',
  mcpLive: 'v2-08-mcp-live.mp4',
} as const;

export const SHOTS = {
  grid: 'shot-grid.png',
  search: 'shot-search.png',
  detail: 'shot-detail.png',
  video: 'shot-video.png',
  mcp: 'shot-mcp.png',
} as const;

export const HERO_COUNT = 16;

export type MediaKind = 'video' | 'image' | 'photo' | 'card';

export type ResolvedMedia = {
  kind: MediaKind;
  src: string | null;
  fallbackSrc: string | null;
  label: string;
  tint: string;
};

const STUDIO_TINTS = [
  '#1B2438',
  '#243044',
  '#1A2A28',
  '#2A2230',
  '#1C2834',
  '#242018',
];

export const mediaUrl = (mediaBase: string, file: string): string =>
  staticFile(`${mediaBase}/${file}`);

export const heroPhotoUrl = (
  mediaBase: string,
  index: number,
  ext: 'jpg' | 'png' = 'jpg',
): string => {
  const id = String(((index - 1) % HERO_COUNT) + 1).padStart(2, '0');
  return staticFile(`${mediaBase}/hero-photos/${id}.${ext}`);
};

export const studioTint = (seed: number): string =>
  STUDIO_TINTS[Math.abs(seed) % STUDIO_TINTS.length];

const probeCache = new Map<string, Promise<boolean>>();

export const probeUrl = (url: string): Promise<boolean> => {
  const cached = probeCache.get(url);
  if (cached) {
    return cached;
  }
  const pending = fetch(url)
    .then((res) => res.ok)
    .catch(() => false);
  probeCache.set(url, pending);
  return pending;
};

export const firstExisting = async (
  urls: string[],
): Promise<string | null> => {
  for (const url of urls) {
    if (await probeUrl(url)) {
      return url;
    }
  }
  return null;
};

export const resolveHeroPhoto = async (
  mediaBase: string,
  index: number,
): Promise<string | null> =>
  firstExisting([
    heroPhotoUrl(mediaBase, index, 'jpg'),
    heroPhotoUrl(mediaBase, index, 'png'),
  ]);

export const resolveClip = async (opts: {
  mediaBase: string;
  video?: string;
  image?: string;
  photoIndex?: number;
  label: string;
  tintSeed?: number;
}): Promise<ResolvedMedia> => {
  const {mediaBase, video, image, photoIndex = 1, label, tintSeed = 0} = opts;
  const tint = studioTint(tintSeed);

  if (video) {
    const videoSrc = mediaUrl(mediaBase, video);
    if (await probeUrl(videoSrc)) {
      const imageFallback = image
        ? await firstExisting([mediaUrl(mediaBase, image)])
        : null;
      const photoFallback = await resolveHeroPhoto(mediaBase, photoIndex);
      return {
        kind: 'video',
        src: videoSrc,
        fallbackSrc: imageFallback ?? photoFallback,
        label,
        tint,
      };
    }
  }

  if (image) {
    const imageSrc = mediaUrl(mediaBase, image);
    if (await probeUrl(imageSrc)) {
      return {
        kind: 'image',
        src: imageSrc,
        fallbackSrc: await resolveHeroPhoto(mediaBase, photoIndex),
        label,
        tint,
      };
    }
  }

  const photo = await resolveHeroPhoto(mediaBase, photoIndex);
  if (photo) {
    return {
      kind: 'photo',
      src: photo,
      fallbackSrc: null,
      label,
      tint,
    };
  }

  return {
    kind: 'card',
    src: null,
    fallbackSrc: null,
    label,
    tint,
  };
};

export const soundtrackUrl = (): string => staticFile('audio/soundtrack.wav');
