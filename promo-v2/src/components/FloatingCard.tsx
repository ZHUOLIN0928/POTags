import React from 'react';
import {Img, interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {SPRING_POP} from '../lib/theme';

export const FloatingCard: React.FC<{
  src: string;
  appearAt: number;
  x: number;
  y: number;
  z?: number;
  rotateY?: number;
  rotateZ?: number;
  width?: number;
  height?: number;
}> = ({src, appearAt, x, y, z = 180, rotateY = -12, rotateZ = -4, width = 280, height = 190}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const local = Math.max(0, frame - appearAt);
  const pop = spring({frame: local, fps, config: SPRING_POP});
  const opacity = interpolate(local, [0, 6], [0, 1], {extrapolateRight: 'clamp'});
  const lift = interpolate(pop, [0, 1], [40, 0]);

  return (
    <div
      style={{
        position: 'absolute',
        left: x,
        top: y,
        width,
        height,
        opacity,
        transform: `translateZ(${z}px) translateY(${lift}px) rotateY(${rotateY}deg) rotateZ(${rotateZ}deg) scale(${interpolate(pop, [0, 1], [0.7, 1])})`,
        transformStyle: 'preserve-3d',
        borderRadius: 16,
        overflow: 'hidden',
        boxShadow: '0 28px 50px rgba(0,0,0,0.5), 0 0 0 1px rgba(255,255,255,0.16)',
      }}
    >
      <Img src={src} style={{width: '100%', height: '100%', objectFit: 'cover'}} />
    </div>
  );
};
