import {staticFile} from 'remotion';

export type PromoMedia = {
  heroGrid: string;
  searchNeon: string;
  searchMountain: string;
  searchCoffee: string;
  searchCat: string;
  detailTags: string;
  videoPlayback: string;
  mcpLive: string;
  shotGrid: string;
  shotSearch: string;
  shotNeon: string;
  shotMountain: string;
  shotCoffee: string;
  shotCat: string;
  shotDetail: string;
  shotVideo: string;
  shotMcp: string;
  photos: string[];
  soundtrack: string;
};

const media = (name: string) => staticFile(`media/${name}`);

export const resolveMedia = (): PromoMedia => ({
  heroGrid: media('v2-01-hero-grid.mp4'),
  searchNeon: media('v2-02-search-neon.mp4'),
  searchMountain: media('v2-03-search-mountain.mp4'),
  searchCoffee: media('v2-04-search-coffee.mp4'),
  searchCat: media('v2-05-search-cat.mp4'),
  detailTags: media('v2-06-detail-tags.mp4'),
  videoPlayback: media('v2-07-video-playback.mp4'),
  mcpLive: media('v2-08-mcp-live.mp4'),
  shotGrid: media('shot-grid.png'),
  shotSearch: media('shot-search.png'),
  shotNeon: media('shot-neon.png'),
  shotMountain: media('shot-mountain.png'),
  shotCoffee: media('shot-coffee.png'),
  shotCat: media('shot-cat.png'),
  shotDetail: media('shot-detail.png'),
  shotVideo: media('shot-video.png'),
  shotMcp: media('shot-mcp.png'),
  photos: Array.from({length: 16}, (_, i) =>
    media(`hero-photos/${String(i + 1).padStart(2, '0')}.jpg`),
  ),
  soundtrack: staticFile('audio/soundtrack.wav'),
});
