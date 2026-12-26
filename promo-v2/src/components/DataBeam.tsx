import React from 'react';
import {interpolate, useCurrentFrame} from 'remotion';

export const DataBeam: React.FC<{progress: number}> = ({progress}) => {
  const frame = useCurrentFrame();
  const pulse = 0.45 + 0.55 * Math.abs(Math.sin(frame / 6));
  const dash = interpolate(progress, [0, 1], [420, 0]);
  return (
    <svg
      width="1920"
      height="1080"
      style={{position: 'absolute', inset: 0, pointerEvents: 'none'}}
    >
      <defs>
        <linearGradient id="beam" x1="0" x2="1">
          <stop offset="0%" stopColor="#2F6BFF" stopOpacity="0" />
          <stop offset="50%" stopColor="#7AB0FF" stopOpacity={0.95 * pulse} />
          <stop offset="100%" stopColor="#5EEAD4" stopOpacity="0" />
        </linearGradient>
      </defs>
      <path
        d="M 620 560 C 820 360, 1100 360, 1300 560"
        fill="none"
        stroke="url(#beam)"
        strokeWidth="4"
        strokeDasharray="420"
        strokeDashoffset={dash}
        filter="drop-shadow(0 0 10px rgba(80,150,255,0.8))"
      />
    </svg>
  );
};
