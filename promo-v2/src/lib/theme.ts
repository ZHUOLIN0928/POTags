export const COLORS = {
  obsidian: '#050507',
  ink: '#0B0B10',
  glass: 'rgba(18, 18, 24, 0.62)',
  glassStroke: 'rgba(255,255,255,0.16)',
  white: '#F5F5F7',
  mute: 'rgba(245,245,247,0.62)',
  accent: '#2F6BFF',
  accentSoft: 'rgba(47,107,255,0.35)',
  gold: '#F5C16C',
  mint: '#5EEAD4',
  trafficRed: '#FF5F57',
  trafficYellow: '#FEBC2E',
  trafficGreen: '#28C840',
} as const;

export const FONT =
  '"SF Pro Display", "SF Pro Text", -apple-system, BlinkMacSystemFont, "Inter", "Helvetica Neue", sans-serif';

export const SPRING_SLAM = {damping: 13, stiffness: 220, mass: 0.62};
export const SPRING_SNAP = {damping: 16, stiffness: 280, mass: 0.55};
export const SPRING_POP = {damping: 12, stiffness: 260, mass: 0.5};
export const SPRING_CAMERA = {damping: 22, stiffness: 90, mass: 1.05};
export const SPRING_WINDOW = {damping: 18, stiffness: 120, mass: 0.9};
