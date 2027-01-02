import React from 'react';
import {OffthreadVideo, Img, interpolate, useCurrentFrame} from 'remotion';
import {COLORS, FONT} from '../lib/theme';

type Tilt = {
  rotateX: number;
  rotateY: number;
  rotateZ?: number;
  translateZ?: number;
  scale?: number;
};

type Props = {
  src: string;
  poster?: string;
  width?: number;
  height?: number;
  tilt: Tilt;
  sheen?: boolean;
  glow?: boolean;
  reflection?: boolean;
  video?: boolean;
  startFrom?: number;
};

export const MacWindow: React.FC<Props> = ({
  src,
  poster,
  width = 1180,
  height = 740,
  tilt,
  sheen = true,
  glow = true,
  reflection = true,
  video = true,
  startFrom = 0,
}) => {
  const frame = useCurrentFrame();
  const sheenX = interpolate(frame % 90, [0, 90], [-30, 130]);
  const transform = `rotateX(${tilt.rotateX}deg) rotateY(${tilt.rotateY}deg) rotateZ(${tilt.rotateZ ?? 0}deg) translateZ(${tilt.translateZ ?? 0}px) scale(${tilt.scale ?? 1})`;

  const mediaStyle: React.CSSProperties = {
    width: '100%',
    height: '100%',
    objectFit: 'cover',
    display: 'block',
  };

  return (
    <div
      style={{
        position: 'relative',
        width,
        height: reflection ? height + 180 : height,
        transformStyle: 'preserve-3d',
        transform,
      }}
    >
      {glow ? (
        <div
          style={{
            position: 'absolute',
            left: '8%',
            right: '8%',
            top: '18%',
            height: height * 0.7,
            background: 'radial-gradient(ellipse, rgba(47,107,255,0.38), rgba(47,107,255,0) 70%)',
            filter: 'blur(28px)',
            transform: 'translateZ(-80px)',
          }}
        />
      ) : null}
      <div
        style={{
          width,
          height,
          borderRadius: 18,
          overflow: 'hidden',
          background: '#111116',
          boxShadow:
            '0 40px 90px rgba(0,0,0,0.55), 0 0 0 1px rgba(255,255,255,0.12), inset 0 1px 0 rgba(255,255,255,0.18)',
          position: 'relative',
        }}
      >
        <div
          style={{
            height: 42,
            display: 'flex',
            alignItems: 'center',
            padding: '0 16px',
            gap: 8,
            background: 'linear-gradient(180deg, #2A2A32, #1C1C22)',
            borderBottom: '1px solid rgba(255,255,255,0.06)',
            fontFamily: FONT,
            color: COLORS.mute,
            fontSize: 13,
            letterSpacing: '-0.02em',
          }}
        >
          <span style={{width: 11, height: 11, borderRadius: 99, background: COLORS.trafficRed}} />
          <span style={{width: 11, height: 11, borderRadius: 99, background: COLORS.trafficYellow}} />
          <span style={{width: 11, height: 11, borderRadius: 99, background: COLORS.trafficGreen}} />
          <span style={{marginLeft: 12}}>POTags</span>
        </div>
        <div style={{position: 'absolute', inset: '42px 0 0 0', background: '#0B0B10'}}>
          {video ? (
            <OffthreadVideo src={src} startFrom={startFrom} muted style={mediaStyle} />
          ) : (
            <Img src={poster ?? src} style={mediaStyle} />
          )}
        </div>
        {sheen ? (
          <div
            style={{
              position: 'absolute',
              inset: 0,
              background: `linear-gradient(115deg, transparent ${sheenX - 18}%, rgba(255,255,255,0.18) ${sheenX}%, transparent ${sheenX + 16}%)`,
              mixBlendMode: 'screen',
              pointerEvents: 'none',
            }}
          />
        ) : null}
        <div
          style={{
            position: 'absolute',
            inset: 0,
            borderRadius: 18,
            boxShadow: 'inset 0 0 0 1px rgba(255,255,255,0.14)',
            pointerEvents: 'none',
          }}
        />
      </div>
      {reflection ? (
        <div
          style={{
            width,
            height: 160,
            marginTop: 10,
            overflow: 'hidden',
            transform: 'scaleY(-1)',
            opacity: 0.22,
            maskImage: 'linear-gradient(to bottom, rgba(0,0,0,0.7), transparent 78%)',
            WebkitMaskImage: 'linear-gradient(to bottom, rgba(0,0,0,0.7), transparent 78%)',
            filter: 'blur(1.2px)',
          }}
        >
          {video ? (
            <OffthreadVideo src={src} startFrom={startFrom} muted style={{...mediaStyle, height}} />
          ) : (
            <Img src={poster ?? src} style={{...mediaStyle, height}} />
          )}
        </div>
      ) : null}
    </div>
  );
};
