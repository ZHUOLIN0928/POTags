import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {COLORS, FONT, SPRING_POP} from '../lib/theme';

export const SearchPill: React.FC<{
  query: string;
  appearAt?: number;
  typedChars?: number;
}> = ({query, appearAt = 0, typedChars}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const local = Math.max(0, frame - appearAt);
  const pop = spring({frame: local, fps, config: SPRING_POP});
  const chars = typedChars ?? Math.min(query.length, Math.floor(local / 3));
  const shown = query.slice(0, chars);
  const caret = Math.floor(frame / 8) % 2 === 0;
  const scale = interpolate(pop, [0, 1], [0.82, 1]);

  return (
    <div
      style={{
        transform: `translateZ(140px) scale(${scale})`,
        transformStyle: 'preserve-3d',
        minWidth: 420,
        height: 74,
        padding: '0 28px',
        borderRadius: 40,
        display: 'flex',
        alignItems: 'center',
        gap: 14,
        background: 'rgba(22,22,28,0.62)',
        border: '1px solid rgba(255,255,255,0.18)',
        boxShadow: '0 24px 60px rgba(0,0,0,0.45), inset 0 1px 0 rgba(255,255,255,0.2)',
        backdropFilter: 'blur(22px)',
        fontFamily: FONT,
        color: COLORS.white,
        fontSize: 30,
        letterSpacing: '-0.03em',
      }}
    >
      <div
        style={{
          width: 22,
          height: 22,
          borderRadius: 99,
          border: '2.5px solid rgba(255,255,255,0.8)',
          position: 'relative',
        }}
      >
        <div
          style={{
            position: 'absolute',
            width: 9,
            height: 2.5,
            background: 'rgba(255,255,255,0.8)',
            right: -6,
            bottom: -1,
            transform: 'rotate(45deg)',
          }}
        />
      </div>
      <span>
        {shown}
        <span style={{opacity: caret ? 1 : 0, color: COLORS.accent}}>|</span>
      </span>
    </div>
  );
};
