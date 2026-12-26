import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {poseTransform, type Pose} from '../lib/motion';
import {SPRING_POP} from '../lib/theme';
import {HeroPhoto} from './MediaFill';

type Props = {
  mediaBase: string;
  photoIndex: number;
  delay?: number;
  width?: number;
  height?: number;
  pose: Pose;
};

export const FloatingCard: React.FC<Props> = ({
  mediaBase,
  photoIndex,
  delay = 0,
  width = 280,
  height = 190,
  pose,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const pop = spring({
    frame: Math.max(0, frame - delay),
    fps,
    config: SPRING_POP,
  });
  const z = interpolate(pop, [0, 1], [pose.translateZ - 160, pose.translateZ]);
  const scale = interpolate(pop, [0, 1], [0.72, 1]);

  return (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top: '50%',
        width,
        height,
        marginLeft: -width / 2,
        marginTop: -height / 2,
        transform: poseTransform({...pose, translateZ: z, scale}),
        transformStyle: 'preserve-3d',
        opacity: interpolate(pop, [0, 0.18], [0, 1], {extrapolateRight: 'clamp'}),
        borderRadius: 16,
        overflow: 'hidden',
        border: '1px solid rgba(255,255,255,0.18)',
        boxShadow:
          '0 28px 70px rgba(0,0,0,0.55), 0 0 30px rgba(47,107,255,0.16)',
      }}
    >
      <HeroPhoto mediaBase={mediaBase} index={photoIndex} />
    </div>
  );
};
