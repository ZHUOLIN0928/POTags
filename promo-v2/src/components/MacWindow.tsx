import React from 'react';
import {interpolate, useCurrentFrame} from 'remotion';
import {poseTransform, type Pose} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';
import {MediaFill} from './MediaFill';

type Props = {
  mediaBase: string;
  video?: string;
  image?: string;
  photoIndex?: number;
  label: string;
  title?: string;
  width?: number;
  height?: number;
  pose: Pose;
  sheen?: boolean;
  glow?: boolean;
  reflection?: boolean;
  opacity?: number;
  children?: React.ReactNode;
};

export const MacWindow: React.FC<Props> = ({
  mediaBase,
  video,
  image,
  photoIndex = 1,
  label,
  title = 'POTags',
  width = 1280,
  height = 800,
  pose,
  sheen = true,
  glow = true,
  reflection = true,
  opacity = 1,
  children,
}) => {
  const frame = useCurrentFrame();
  const sheenX = interpolate(frame % 96, [0, 96], [-30, 130]);
  const transform = poseTransform(pose);

  const chrome = (
    <div
      style={{
        width,
        height,
        borderRadius: 22,
        overflow: 'hidden',
        background: COLORS.glass,
        border: `1px solid ${COLORS.glassStroke}`,
        boxShadow: glow
          ? '0 40px 120px rgba(0,0,0,0.62), 0 0 90px rgba(47,107,255,0.22), inset 0 1px 0 rgba(255,255,255,0.18)'
          : '0 30px 80px rgba(0,0,0,0.55)',
        position: 'relative',
        transformStyle: 'preserve-3d',
      }}
    >
      <div
        style={{
          height: 52,
          display: 'flex',
          alignItems: 'center',
          padding: '0 18px',
          gap: 8,
          background:
            'linear-gradient(180deg, rgba(255,255,255,0.10) 0%, rgba(18,18,24,0.35) 100%)',
          borderBottom: '1px solid rgba(255,255,255,0.08)',
        }}
      >
        <span style={{width: 12, height: 12, borderRadius: 99, background: COLORS.trafficRed}} />
        <span style={{width: 12, height: 12, borderRadius: 99, background: COLORS.trafficYellow}} />
        <span style={{width: 12, height: 12, borderRadius: 99, background: COLORS.trafficGreen}} />
        <div
          style={{
            flex: 1,
            textAlign: 'center',
            fontFamily: FONT,
            fontWeight: 700,
            letterSpacing: '-0.04em',
            fontSize: 15,
            color: COLORS.mute,
            marginRight: 52,
          }}
        >
          {title}
        </div>
      </div>
      <div style={{position: 'relative', width: '100%', height: height - 52, background: '#07070A'}}>
        {children ?? (
          <MediaFill
            mediaBase={mediaBase}
            video={video}
            image={image}
            photoIndex={photoIndex}
            label={label}
          />
        )}
      </div>
      {sheen ? (
        <div
          style={{
            position: 'absolute',
            inset: 0,
            background: `linear-gradient(118deg, transparent ${sheenX - 16}%, rgba(255,255,255,0.16) ${sheenX}%, transparent ${sheenX + 16}%)`,
            mixBlendMode: 'screen',
            pointerEvents: 'none',
          }}
        />
      ) : null}
      <div
        style={{
          position: 'absolute',
          inset: 0,
          borderRadius: 22,
          boxShadow: 'inset 0 0 0 1px rgba(255,255,255,0.08)',
          pointerEvents: 'none',
        }}
      />
    </div>
  );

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
        transform,
        transformStyle: 'preserve-3d',
        opacity,
        overflow: 'visible',
      }}
    >
      {glow ? (
        <div
          style={{
            position: 'absolute',
            inset: -40,
            borderRadius: 40,
            background:
              'radial-gradient(ellipse at 50% 40%, rgba(47,107,255,0.28) 0%, rgba(47,107,255,0.0) 68%)',
            filter: 'blur(18px)',
            transform: 'translateZ(-40px) rotateX(0deg) rotateY(0deg) rotateZ(0deg)',
            pointerEvents: 'none',
          }}
        />
      ) : null}
      {chrome}
      {reflection ? (
        <div
          style={{
            position: 'absolute',
            left: 0,
            top: height + 10,
            width,
            height: height * 0.42,
            transform:
              'rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(-8px) scaleY(-1)',
            transformOrigin: '50% 0%',
            opacity: 0.55,
            maskImage: 'linear-gradient(to bottom, rgba(0,0,0,0.85), transparent 92%)',
            WebkitMaskImage:
              'linear-gradient(to bottom, rgba(0,0,0,0.85), transparent 92%)',
            overflow: 'hidden',
            borderRadius: 22,
            pointerEvents: 'none',
          }}
        >
          {chrome}
        </div>
      ) : null}
    </div>
  );
};
