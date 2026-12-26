import React from 'react';
import {interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {slam} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';

type Props = {
  text: string;
  delay?: number;
  size?: number;
  color?: string;
  sweep?: boolean;
  align?: 'center' | 'left';
  y?: number;
  opacity?: number;
  whipX?: number;
};

export const KineticTitle: React.FC<Props> = ({
  text,
  delay = 0,
  size = 108,
  color = COLORS.white,
  sweep = false,
  align = 'center',
  y = 0,
  opacity = 1,
  whipX = 0,
}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const s = slam(frame, fps, delay);
  const scale = interpolate(s, [0, 1], [1.22, 1]);
  const lift = interpolate(s, [0, 1], [54, 0]);
  const rotX = interpolate(s, [0, 1], [18, 0]);
  const rotY = interpolate(s, [0, 1], [-10, 0]);
  const z = interpolate(s, [0, 1], [-80, 40]);
  const sweepX = interpolate(frame - delay, [8, 38], [-40, 140], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <div
      style={{
        position: 'absolute',
        left: align === 'center' ? 0 : 120,
        right: align === 'center' ? 0 : undefined,
        top: '50%',
        display: 'flex',
        justifyContent: align === 'center' ? 'center' : 'flex-start',
        transform: `perspective(1800px) rotateX(${rotX}deg) rotateY(${rotY}deg) rotateZ(0deg) translateZ(${z}px) translateX(${whipX}px) translateY(${y + lift}px) scale(${scale})`,
        transformStyle: 'preserve-3d',
        opacity: opacity * interpolate(s, [0, 0.18], [0, 1], {extrapolateRight: 'clamp'}),
        pointerEvents: 'none',
      }}
    >
      <div
        style={{
          position: 'relative',
          fontFamily: FONT,
          fontWeight: 800,
          fontSize: size,
          letterSpacing: '-0.04em',
          color,
          lineHeight: 0.92,
          textAlign: align,
          textShadow: '0 18px 60px rgba(0,0,0,0.55)',
        }}
      >
        {text}
        {sweep ? (
          <div
            style={{
              position: 'absolute',
              inset: 0,
              background: `linear-gradient(105deg, transparent ${sweepX - 18}%, rgba(255,255,255,0.0) ${sweepX - 8}%, rgba(255,255,255,0.85) ${sweepX}%, rgba(180,210,255,0.55) ${sweepX + 6}%, transparent ${sweepX + 18}%)`,
              mixBlendMode: 'screen',
              WebkitBackgroundClip: 'text',
              backgroundClip: 'text',
              color: 'transparent',
              pointerEvents: 'none',
            }}
          >
            {text}
          </div>
        ) : null}
      </div>
    </div>
  );
};
