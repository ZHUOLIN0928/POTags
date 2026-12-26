export const FPS = 60;
export const BPM = 126;
export const WIDTH = 1920;
export const HEIGHT = 1080;
export const DURATION_SEC = 54;
export const DURATION_FRAMES = DURATION_SEC * FPS;
export const BEAT_FRAMES = (60 * FPS) / BPM; // 28.571428...

/** 1-indexed musical beat → composition frame. */
export const beatFrame = (beat: number): number =>
  Math.round(((beat - 1) * 60 * FPS) / BPM);

export const ACT = {
  coldOpen: {startBeat: 1, endBeat: 13, start: beatFrame(1), end: beatFrame(13)},
  hero: {startBeat: 13, endBeat: 32, start: beatFrame(13), end: beatFrame(32)},
  search: {startBeat: 32, endBeat: 59, start: beatFrame(32), end: beatFrame(59)},
  ai: {startBeat: 59, endBeat: 83, start: beatFrame(59), end: beatFrame(83)},
  architecture: {startBeat: 83, endBeat: 101, start: beatFrame(83), end: beatFrame(101)},
  climax: {startBeat: 101, endBeat: 115, start: beatFrame(101), end: DURATION_FRAMES},
} as const;

export const CUES = {
  memories: beatFrame(1),
  zeroCloud: beatFrame(3),
  instantRecall: beatFrame(5),
  flashSlices: beatFrame(7),
  meet: beatFrame(9),
  heroIn: beatFrame(13),
  searchNeon: beatFrame(32),
  searchMountain: beatFrame(38),
  searchSplit: beatFrame(44),
  searchTri: beatFrame(50),
  searchPunch: beatFrame(54),
  aiTags: beatFrame(59),
  videoPlayback: beatFrame(70),
  specGrid: beatFrame(83),
  dualWindow: beatFrame(90),
  gallery: beatFrame(101),
  hardCut: beatFrame(109),
  endSlate: beatFrame(109),
} as const;

export const localFrame = (frame: number, start: number): number => frame - start;
