import React from 'react';
import {interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import {COLORS, FONT, SPRING_SLAM} from '../lib/theme';

type Props = {
  text: string;
  appearAt?: number;
  size?: number;
  sheen?: boolean;
  y?: number;
};

export const KineticTitle: React.FC<Props> = ({
  text,
  appearAt = 0,
  size = 92,
  sheen = false,
  y = 0,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const local = Math.max(0, frame - appearAt);
  const slam = spring({frame: local, fps, config: SPRING_SLAM});
  const opacity = interpolate(local, [0, 6], [0, 1], {extrapolateRight: 'clamp'});
  const yOff = interpolate(slam, [0, 1], [48, 0]);
  const scale = interpolate(slam, [0, 1], [0.86, 1]);
  const blur = interpolate(local, [0, 8], [10, 0], {extrapolateRight: 'clamp'});
  const sheenX = interpolate(local, [8, 36], [-40, 140], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <div
      style={{
        position: 'absolute',
        left: 0,
        right: 0,
        top: '50%',
        transform: `translateY(calc(-50% + ${y + yOff}px)) scale(${scale})`,
        textAlign: 'center',
        opacity,
        filter: `blur(${blur}px)`,
        fontFamily: FONT,
        fontWeight: 760,
        fontSize: size,
        letterSpacing: '-0.045em',
        color: COLORS.white,
        lineHeight: 1.02,
        textShadow: '0 18px 60px rgba(0,0,0,0.45)',
      }}
    >
      <span style={{position: 'relative', display: 'inline-block'}}>
        {text}
        {sheen ? (
          <span
            style={{
              position: 'absolute',
              inset: 0,
              background: `linear-gradient(105deg, transparent ${sheenX - 18}%, rgba(255,255,255,0.85) ${sheenX}%, transparent ${sheenX + 18}%)`,
              WebkitBackgroundClip: 'text',
              backgroundClip: 'text',
              color: 'transparent',
              mixBlendMode: 'screen',
            }}
          >
            {text}
          </span>
        ) : null}
      </span>
    </div>
  );
};
