import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {COLORS, FONT, SPRING_SNAP} from '../lib/theme';

export const SpecCard: React.FC<{
  title: string;
  subtitle: string;
  appearAt: number;
  rotateY?: number;
}> = ({title, subtitle, appearAt, rotateY = -16}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const local = Math.max(0, frame - appearAt);
  const snap = spring({frame: local, fps, config: SPRING_SNAP});
  const opacity = interpolate(local, [0, 5], [0, 1], {extrapolateRight: 'clamp'});

  return (
    <div
      style={{
        width: 300,
        height: 168,
        opacity,
        transform: `perspective(1200px) rotateY(${rotateY}deg) rotateX(8deg) translateZ(${interpolate(snap, [0, 1], [-80, 0])}px) scale(${interpolate(snap, [0, 1], [0.8, 1])})`,
        borderRadius: 20,
        padding: 24,
        background: 'linear-gradient(180deg, rgba(32,32,40,0.92), rgba(14,14,18,0.92))',
        border: '1px solid rgba(255,255,255,0.12)',
        boxShadow: '0 24px 50px rgba(0,0,0,0.45)',
        fontFamily: FONT,
        color: COLORS.white,
      }}
    >
      <div style={{fontSize: 26, fontWeight: 740, letterSpacing: '-0.04em'}}>{title}</div>
      <div style={{marginTop: 10, fontSize: 16, color: COLORS.mute, letterSpacing: '-0.02em'}}>
        {subtitle}
      </div>
    </div>
  );
};
