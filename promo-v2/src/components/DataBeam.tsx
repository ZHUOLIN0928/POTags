import React from 'react';
import {interpolate, useCurrentFrame} from 'remotion';
import {COLORS} from '../lib/theme';

type Props = {
  progress?: number;
  opacity?: number;
};

export const DataBeam: React.FC<Props> = ({progress = 1, opacity = 1}) => {
  const frame = useCurrentFrame();
  const dash = interpolate(progress, [0, 1], [420, 0], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const pulse = interpolate(frame % 40, [0, 20, 40], [0.55, 1, 0.55]);

  return (
    <div
      style={{
        position: 'absolute',
        inset: 0,
        pointerEvents: 'none',
        transform:
          'perspective(1800px) rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(220px)',
        transformStyle: 'preserve-3d',
        opacity,
        zIndex: 12,
      }}
    >
      <svg
        width="1920"
        height="1080"
        viewBox="0 0 1920 1080"
        style={{position: 'absolute', inset: 0}}
      >
        <defs>
          <linearGradient id="beamGrad" x1="0%" y1="0%" x2="100%" y2="0%">
            <stop offset="0%" stopColor={COLORS.accent} stopOpacity="0.1" />
            <stop offset="50%" stopColor="#9FBEFF" stopOpacity="0.95" />
            <stop offset="100%" stopColor={COLORS.accent} stopOpacity="0.1" />
          </linearGradient>
          <filter id="beamGlow" x="-40%" y="-40%" width="180%" height="180%">
            <feGaussianBlur stdDeviation="8" result="blur" />
            <feMerge>
              <feMergeNode in="blur" />
              <feMergeNode in="SourceGraphic" />
            </feMerge>
          </filter>
        </defs>
        <path
          d="M 520 500 C 760 300, 1160 300, 1400 500"
          fill="none"
          stroke="url(#beamGrad)"
          strokeWidth={10}
          strokeLinecap="round"
          strokeDasharray="420"
          strokeDashoffset={dash}
          filter="url(#beamGlow)"
          opacity={pulse}
        />
        <path
          d="M 520 500 C 760 300, 1160 300, 1400 500"
          fill="none"
          stroke="rgba(255,255,255,0.9)"
          strokeWidth={2.5}
          strokeDasharray="420"
          strokeDashoffset={dash}
        />
      </svg>
    </div>
  );
};
