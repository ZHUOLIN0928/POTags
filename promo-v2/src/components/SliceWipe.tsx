import React from 'react';
import {AbsoluteFill, interpolate} from 'remotion';

type Props = {
  progress: number;
  reverse?: boolean;
  children: React.ReactNode;
};

export const SliceWipe: React.FC<Props> = ({
  progress,
  reverse = false,
  children,
}) => {
  const p = interpolate(progress, [0, 1], [0, 140], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const clip = reverse
    ? `polygon(${100 - p}% 0, 100% 0, 100% 100%, ${120 - p}% 100%)`
    : `polygon(0 0, ${p}% 0, ${p - 22}% 100%, 0 100%)`;

  return (
    <AbsoluteFill
      style={{
        clipPath: clip,
        transform:
          'perspective(1800px) rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(0px)',
        transformStyle: 'preserve-3d',
      }}
    >
      {children}
    </AbsoluteFill>
  );
};

export const sliceProgress = (
  frame: number,
  start: number,
  duration = 14,
): number =>
  interpolate(frame, [start, start + duration], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
