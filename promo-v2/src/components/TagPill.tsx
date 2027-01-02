import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {COLORS, FONT, SPRING_POP} from '../lib/theme';

export const TagPill: React.FC<{
  label: string;
  appearAt: number;
  x: number;
  y: number;
  z?: number;
}> = ({label, appearAt, x, y, z = 160}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const local = Math.max(0, frame - appearAt);
  const pop = spring({frame: local, fps, config: SPRING_POP});
  const opacity = interpolate(local, [0, 5], [0, 1], {extrapolateRight: 'clamp'});

  return (
    <div
      style={{
        position: 'absolute',
        left: x,
        top: y,
        opacity,
        transform: `translateZ(${z}px) scale(${interpolate(pop, [0, 1], [0.6, 1])})`,
        padding: '12px 20px',
        borderRadius: 999,
        background: 'rgba(18,22,34,0.7)',
        border: '1px solid rgba(47,107,255,0.55)',
        boxShadow: '0 0 24px rgba(47,107,255,0.35), 0 16px 30px rgba(0,0,0,0.4)',
        color: COLORS.white,
        fontFamily: FONT,
        fontSize: 22,
        letterSpacing: '-0.03em',
        fontWeight: 650,
        whiteSpace: 'nowrap',
      }}
    >
      {label}
    </div>
  );
};
