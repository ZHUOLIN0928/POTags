import React from 'react';
import {AbsoluteFill, interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {MacWindow} from '../components/MacWindow';
import {StudioBackground} from '../components/StudioBackground';
import type {PromoMedia} from '../lib/assets';
import {COLORS, FONT, SPRING_WINDOW} from '../lib/theme';
import {ACT} from '../lib/timing';

export const Act2HeroReveal: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const enter = spring({frame, fps, config: SPRING_WINDOW});
  const orbit = interpolate(frame, [0, ACT.hero.end - ACT.hero.start], [0, 1], {
    extrapolateRight: 'clamp',
  });
  const rotateY = interpolate(orbit, [0, 1], [-24, 10]);
  const rotateX = interpolate(orbit, [0, 1], [14, 4]);
  const x = interpolate(enter, [0, 1], [420, 0]);
  const callout = interpolate(frame, [40, 58], [0, 1], {extrapolateRight: 'clamp'});

  return (
    <AbsoluteFill>
      <StudioBackground intensity={1.15} />
      <AbsoluteFill
        style={{
          perspective: 1800,
          perspectiveOrigin: '50% 46%',
          justifyContent: 'center',
          alignItems: 'center',
        }}
      >
        <div
          style={{
            transform: `translateX(${x}px) translateY(20px)`,
            transformStyle: 'preserve-3d',
          }}
        >
          <MacWindow
            src={media.heroGrid}
            poster={media.shotGrid}
            tilt={{rotateX, rotateY, rotateZ: -2, translateZ: -120, scale: 1.02}}
          />
        </div>
      </AbsoluteFill>
      <div
        style={{
          position: 'absolute',
          right: 88,
          top: 96,
          opacity: callout,
          transform: `translateY(${(1 - callout) * 16}px)`,
          fontFamily: FONT,
          color: COLORS.white,
          textAlign: 'right',
        }}
      >
        <div style={{fontSize: 22, letterSpacing: '-0.03em', color: COLORS.mute}}>
          Native Swift 6 + Rust
        </div>
        <div style={{fontSize: 34, fontWeight: 740, letterSpacing: '-0.04em', marginTop: 6}}>
          60fps Local-First Library
        </div>
      </div>
    </AbsoluteFill>
  );
};
