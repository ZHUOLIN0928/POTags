import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {MacWindow} from '../components/MacWindow';
import {Stage3D} from '../components/StudioBackground';
import {CLIPS, SHOTS} from '../lib/assets';
import {cameraSpring, mixPose, type Pose} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';

type Props = {mediaBase: string};

const ENTER: Pose = {
  rotateX: 14,
  rotateY: -24,
  rotateZ: -2,
  translateZ: -120,
};

const SETTLE: Pose = {
  rotateX: 10,
  rotateY: -8,
  rotateZ: -1.5,
  translateZ: 12,
};

export const Act2HeroReveal: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();
  const {fps, durationInFrames} = useVideoConfig();
  const enter = cameraSpring(frame, fps, 0);
  const orbit = interpolate(frame, [18, durationInFrames - 12], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const pose = mixPose(ENTER, SETTLE, Math.min(1, enter * 0.35 + orbit * 0.65));
  const callout = interpolate(frame, [36, 58], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <Stage3D perspective={1800}>
        <MacWindow
          mediaBase={mediaBase}
          video={CLIPS.heroGrid}
          image={SHOTS.grid}
          photoIndex={1}
          label="Library grid"
          title="POTags — Library"
          width={1180}
          height={740}
          pose={pose}
        />
        <div
          style={{
            position: 'absolute',
            right: 86,
            top: 92,
            transform: `perspective(1800px) rotateX(6deg) rotateY(-12deg) rotateZ(0deg) translateZ(160px) translateY(${(1 - callout) * 24}px)`,
            transformStyle: 'preserve-3d',
            opacity: callout,
            padding: '18px 22px',
            borderRadius: 16,
            background: 'rgba(18,18,24,0.70)',
            border: `1px solid ${COLORS.glassStroke}`,
            boxShadow: '0 18px 50px rgba(0,0,0,0.45)',
          }}
        >
          <div
            style={{
              fontFamily: FONT,
              fontWeight: 800,
              letterSpacing: '-0.04em',
              fontSize: 26,
              color: COLORS.white,
            }}
          >
            Native Swift 6 + Rust
          </div>
          <div
            style={{
              marginTop: 6,
              fontFamily: FONT,
              fontWeight: 700,
              letterSpacing: '-0.04em',
              fontSize: 18,
              color: COLORS.accent,
            }}
          >
            60fps Local-First Library
          </div>
        </div>
      </Stage3D>
    </AbsoluteFill>
  );
};
