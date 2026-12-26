import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {COLORS} from '../lib/theme';

type Props = {
  intensity?: number;
  accent?: boolean;
};

export const StudioBackground: React.FC<Props> = ({
  intensity = 1,
  accent = true,
}) => {
  const frame = useCurrentFrame();
  const drift = interpolate(frame % 240, [0, 120, 240], [0, 18, 0]);
  const pulse = interpolate(frame % 90, [0, 45, 90], [0.82, 1, 0.82]);

  return (
    <AbsoluteFill style={{backgroundColor: COLORS.obsidian, overflow: 'hidden'}}>
      <AbsoluteFill
        style={{
          background: `radial-gradient(ellipse 78% 58% at 50% ${18 + drift * 0.15}%, rgba(255,255,255,${0.11 * intensity * pulse}) 0%, rgba(47,107,255,${accent ? 0.08 * intensity : 0}) 28%, rgba(5,5,7,0) 62%)`,
        }}
      />
      <AbsoluteFill
        style={{
          background:
            'radial-gradient(ellipse 90% 40% at 50% 108%, rgba(47,107,255,0.10) 0%, rgba(5,5,7,0) 55%)',
        }}
      />
      <AbsoluteFill
        style={{
          opacity: 0.18 * intensity,
          backgroundImage:
            'linear-gradient(rgba(255,255,255,0.035) 1px, transparent 1px), linear-gradient(90deg, rgba(255,255,255,0.035) 1px, transparent 1px)',
          backgroundSize: '80px 80px',
          transform: `perspective(1800px) rotateX(68deg) rotateY(0deg) rotateZ(0deg) translateZ(-280px) translateY(${220 + drift}px)`,
          transformOrigin: '50% 100%',
        }}
      />
      <AbsoluteFill
        style={{
          background:
            'radial-gradient(ellipse at center, rgba(5,5,7,0) 42%, rgba(5,5,7,0.72) 100%)',
        }}
      />
    </AbsoluteFill>
  );
};

export const Stage3D: React.FC<{
  children: React.ReactNode;
  perspective?: number;
  origin?: string;
}> = ({children, perspective = 1800, origin = '50% 44%'}) => {
  return (
    <AbsoluteFill
      style={{
        perspective: `${perspective}px`,
        perspectiveOrigin: origin,
        transformStyle: 'preserve-3d',
      }}
    >
      {children}
    </AbsoluteFill>
  );
};
