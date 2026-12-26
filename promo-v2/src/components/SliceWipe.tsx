import React from 'react';
import {AbsoluteFill, interpolate} from 'remotion';

export const SliceWipe: React.FC<{
  progress: number;
  reverse?: boolean;
  children: React.ReactNode;
}> = ({progress, reverse = false, children}) => {
  const p = Math.max(0, Math.min(1, progress));
  const edge = interpolate(p, [0, 1], reverse ? [120, -20] : [-20, 120]);
  const clip = reverse
    ? `polygon(${edge}% 0%, 120% 0%, 120% 100%, ${edge - 18}% 100%)`
    : `polygon(-20% 0%, ${edge}% 0%, ${edge - 18}% 100%, -20% 100%)`;
  return (
    <AbsoluteFill style={{clipPath: clip, WebkitClipPath: clip}}>{children}</AbsoluteFill>
  );
};
