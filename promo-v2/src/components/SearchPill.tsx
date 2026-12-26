import React from 'react';
import {interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {poseTransform, snap, typedCount, type Pose} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';

type Props = {
  query: string;
  typeStart?: number;
  pose?: Pose;
  opacity?: number;
  width?: number;
};

export const SearchPill: React.FC<Props> = ({
  query,
  typeStart = 0,
  pose = {rotateX: 8, rotateY: -6, rotateZ: 0, translateZ: 140},
  opacity = 1,
  width = 640,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const pop = snap(frame, fps, 0);
  const chars = typedCount(frame, typeStart, query.length, 3);
  const shown = query.slice(0, chars);
  const caretOn = Math.floor(frame / 8) % 2 === 0;
  const scale = interpolate(pop, [0, 1], [0.86, 1]);

  return (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top: 168,
        width,
        marginLeft: -width / 2,
        transform: `${poseTransform({...pose, scale: (pose.scale ?? 1) * scale})}`,
        transformStyle: 'preserve-3d',
        opacity: opacity * interpolate(pop, [0, 0.2], [0, 1], {extrapolateRight: 'clamp'}),
        zIndex: 8,
      }}
    >
      <div
        style={{
          height: 78,
          borderRadius: 22,
          background: 'rgba(18,18,24,0.62)',
          border: `1px solid ${COLORS.glassStroke}`,
          boxShadow:
            '0 24px 70px rgba(0,0,0,0.45), 0 0 40px rgba(47,107,255,0.18), inset 0 1px 0 rgba(255,255,255,0.22)',
          backdropFilter: 'blur(22px)',
          display: 'flex',
          alignItems: 'center',
          padding: '0 26px',
          gap: 16,
        }}
      >
        <div
          style={{
            width: 22,
            height: 22,
            borderRadius: 99,
            border: `2.5px solid ${COLORS.white}`,
            position: 'relative',
            opacity: 0.9,
          }}
        >
          <div
            style={{
              position: 'absolute',
              width: 10,
              height: 2.5,
              background: COLORS.white,
              right: -7,
              bottom: -2,
              transform: 'rotateX(0deg) rotateY(0deg) rotateZ(42deg) translateZ(0px)',
              borderRadius: 2,
            }}
          />
        </div>
        <div
          style={{
            fontFamily: FONT,
            fontWeight: 700,
            letterSpacing: '-0.04em',
            fontSize: 32,
            color: COLORS.white,
            display: 'flex',
            alignItems: 'center',
          }}
        >
          {shown}
          <span
            style={{
              display: 'inline-block',
              width: 3,
              height: 32,
              marginLeft: 3,
              background: COLORS.accent,
              opacity: caretOn ? 1 : 0,
            }}
          />
        </div>
      </div>
    </div>
  );
};
