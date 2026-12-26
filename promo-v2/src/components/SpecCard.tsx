import React from 'react';
import {interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {poseTransform, snap, type Pose} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';

type Props = {
  kicker: string;
  title: string;
  delay?: number;
  pose: Pose;
  width?: number;
};

export const SpecCard: React.FC<Props> = ({
  kicker,
  title,
  delay = 0,
  pose,
  width = 320,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const s = snap(frame, fps, delay);
  const z = interpolate(s, [0, 1], [pose.translateZ - 140, pose.translateZ]);
  const rotY = interpolate(s, [0, 1], [pose.rotateY - 18, pose.rotateY]);

  return (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top: '50%',
        width,
        marginLeft: -width / 2,
        marginTop: -70,
        transform: poseTransform({
          ...pose,
          rotateY: rotY,
          translateZ: z,
        }),
        transformStyle: 'preserve-3d',
        opacity: interpolate(s, [0, 0.2], [0, 1], {extrapolateRight: 'clamp'}),
      }}
    >
      <div
        style={{
          padding: '26px 24px 28px',
          borderRadius: 20,
          background: 'rgba(18,18,24,0.72)',
          border: `1px solid ${COLORS.glassStroke}`,
          boxShadow:
            '0 24px 60px rgba(0,0,0,0.5), 0 0 28px rgba(47,107,255,0.14), inset 0 1px 0 rgba(255,255,255,0.16)',
        }}
      >
        <div
          style={{
            fontFamily: FONT,
            fontWeight: 700,
            letterSpacing: '-0.04em',
            fontSize: 14,
            color: COLORS.accent,
            marginBottom: 10,
          }}
        >
          {kicker}
        </div>
        <div
          style={{
            fontFamily: FONT,
            fontWeight: 800,
            letterSpacing: '-0.04em',
            fontSize: 28,
            color: COLORS.white,
            lineHeight: 1.05,
          }}
        >
          {title}
        </div>
      </div>
    </div>
  );
};
