import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {poseTransform, type Pose} from '../lib/motion';
import {COLORS, FONT, SPRING_POP} from '../lib/theme';

type Props = {
  label: string;
  delay?: number;
  pose: Pose;
  accent?: boolean;
};

export const TagPill: React.FC<Props> = ({
  label,
  delay = 0,
  pose,
  accent = false,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const pop = spring({
    frame: Math.max(0, frame - delay),
    fps,
    config: SPRING_POP,
  });
  const scale = interpolate(pop, [0, 1], [0.4, 1]);
  const z = interpolate(pop, [0, 1], [pose.translateZ - 80, pose.translateZ]);

  return (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top: '50%',
        transform: poseTransform({
          ...pose,
          translateZ: z,
          scale,
        }),
        transformStyle: 'preserve-3d',
        opacity: interpolate(pop, [0, 0.2], [0, 1], {extrapolateRight: 'clamp'}),
      }}
    >
      <div
        style={{
          padding: '12px 20px',
          borderRadius: 999,
          background: accent ? 'rgba(47,107,255,0.82)' : 'rgba(10,10,14,0.88)',
          border: `1px solid ${accent ? 'rgba(47,107,255,0.7)' : COLORS.glassStroke}`,
          boxShadow: accent
            ? '0 0 28px rgba(47,107,255,0.45), 0 16px 40px rgba(0,0,0,0.4)'
            : '0 16px 40px rgba(0,0,0,0.4), inset 0 1px 0 rgba(255,255,255,0.16)',
          color: COLORS.white,
          fontFamily: FONT,
          fontWeight: 700,
          letterSpacing: '-0.04em',
          fontSize: 22,
          whiteSpace: 'nowrap',
        }}
      >
        {label}
      </div>
    </div>
  );
};
