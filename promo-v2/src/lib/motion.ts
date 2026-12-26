import {interpolate, spring} from 'remotion';
import {SPRING_CAMERA, SPRING_SLAM, SPRING_SNAP} from './theme';

export const clamp01 = (n: number): number => Math.min(1, Math.max(0, n));

export const lerp = (a: number, b: number, t: number): number => a + (b - a) * t;

export const fadeWindow = (
  frame: number,
  start: number,
  fadeIn: number,
  holdUntil: number,
  fadeOut: number,
): number => {
  if (frame < start) {
    return 0;
  }
  if (frame < start + fadeIn) {
    return interpolate(frame, [start, start + fadeIn], [0, 1], {
      extrapolateLeft: 'clamp',
      extrapolateRight: 'clamp',
    });
  }
  if (frame < holdUntil) {
    return 1;
  }
  if (frame < holdUntil + fadeOut) {
    return interpolate(frame, [holdUntil, holdUntil + fadeOut], [1, 0], {
      extrapolateLeft: 'clamp',
      extrapolateRight: 'clamp',
    });
  }
  return 0;
};

export const slam = (frame: number, fps: number, delay = 0): number =>
  spring({
    frame: Math.max(0, frame - delay),
    fps,
    config: SPRING_SLAM,
  });

export const snap = (frame: number, fps: number, delay = 0): number =>
  spring({
    frame: Math.max(0, frame - delay),
    fps,
    config: SPRING_SNAP,
  });

export const cameraSpring = (frame: number, fps: number, delay = 0): number =>
  spring({
    frame: Math.max(0, frame - delay),
    fps,
    config: SPRING_CAMERA,
  });

export const whip = (
  frame: number,
  start: number,
  duration: number,
  from: number,
  to: number,
): number =>
  interpolate(frame, [start, start + duration], [from, to], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

export const typedCount = (
  frame: number,
  start: number,
  length: number,
  framesPerChar = 4,
): number => {
  if (frame < start) {
    return 0;
  }
  return Math.min(length, Math.floor((frame - start) / framesPerChar) + 1);
};

export type Pose = {
  rotateX: number;
  rotateY: number;
  rotateZ: number;
  translateZ: number;
  translateX?: number;
  translateY?: number;
  scale?: number;
};

export const poseTransform = (pose: Pose, perspective = 1800): string => {
  const tx = pose.translateX ?? 0;
  const ty = pose.translateY ?? 0;
  const scale = pose.scale ?? 1;
  return [
    `perspective(${perspective}px)`,
    `rotateX(${pose.rotateX}deg)`,
    `rotateY(${pose.rotateY}deg)`,
    `rotateZ(${pose.rotateZ}deg)`,
    `translateZ(${pose.translateZ}px)`,
    `translateX(${tx}px)`,
    `translateY(${ty}px)`,
    `scale(${scale})`,
  ].join(' ');
};

export const mixPose = (a: Pose, b: Pose, t: number): Pose => ({
  rotateX: lerp(a.rotateX, b.rotateX, t),
  rotateY: lerp(a.rotateY, b.rotateY, t),
  rotateZ: lerp(a.rotateZ, b.rotateZ, t),
  translateZ: lerp(a.translateZ, b.translateZ, t),
  translateX: lerp(a.translateX ?? 0, b.translateX ?? 0, t),
  translateY: lerp(a.translateY ?? 0, b.translateY ?? 0, t),
  scale: lerp(a.scale ?? 1, b.scale ?? 1, t),
});
