import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {COLORS} from '../lib/theme';

export const StudioBackground: React.FC<{intensity?: number}> = ({intensity = 1}) => {
  const frame = useCurrentFrame();
  const drift = interpolate(frame % 240, [0, 240], [0, 18]);
  return (
    <AbsoluteFill style={{backgroundColor: COLORS.obsidian, overflow: 'hidden'}}>
      <div
        style={{
          position: 'absolute',
          inset: -80,
          background: `radial-gradient(ellipse 70% 55% at ${50 + drift * 0.15}% 38%, rgba(70,110,255,${0.16 * intensity}) 0%, rgba(5,5,7,0) 62%)`,
        }}
      />
      <div
        style={{
          position: 'absolute',
          inset: 0,
          background:
            'radial-gradient(ellipse 90% 70% at 50% 120%, rgba(255,255,255,0.05) 0%, rgba(5,5,7,0) 55%)',
        }}
      />
      <div
        style={{
          position: 'absolute',
          inset: 0,
          background:
            'radial-gradient(circle at 50% 50%, rgba(0,0,0,0) 42%, rgba(0,0,0,0.55) 100%)',
        }}
      />
    </AbsoluteFill>
  );
};
