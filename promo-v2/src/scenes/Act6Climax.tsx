import React from 'react';
import {AbsoluteFill, Img, interpolate, useCurrentFrame} from 'remotion';
import {KineticTitle} from '../components/KineticTitle';
import {StudioBackground} from '../components/StudioBackground';
import type {PromoMedia} from '../lib/assets';
import {COLORS, FONT} from '../lib/theme';
import {ACT, beatFrame, DURATION_FRAMES} from '../lib/timing';

const localBeat = (beat: number) => beatFrame(beat) - ACT.climax.start;
const HARD = beatFrame(109) - ACT.climax.start;

export const Act6Climax: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const plates = [
    media.shotGrid,
    media.shotNeon,
    media.shotMountain,
    media.shotCoffee,
    media.shotCat,
    media.shotDetail,
    media.shotVideo,
    media.shotMcp,
    ...media.photos.slice(0, 8),
  ];

  if (frame >= HARD) {
    return (
      <AbsoluteFill style={{backgroundColor: COLORS.obsidian}}>
        <StudioBackground intensity={0.7} />
        <KineticTitle text="POTags." appearAt={HARD + 8} size={120} sheen y={-50} />
        <div
          style={{
            position: 'absolute',
            left: 0,
            right: 0,
            top: '58%',
            textAlign: 'center',
            fontFamily: FONT,
            color: COLORS.mute,
            fontSize: 32,
            letterSpacing: '-0.03em',
            opacity: interpolate(frame, [HARD + 16, HARD + 28], [0, 1], {
              extrapolateLeft: 'clamp',
              extrapolateRight: 'clamp',
            }),
          }}
        >
          Local-first. Instant. Yours.
        </div>
        <div
          style={{
            position: 'absolute',
            left: 0,
            right: 0,
            top: '66%',
            textAlign: 'center',
            fontFamily: FONT,
            color: 'rgba(245,245,247,0.78)',
            fontSize: 24,
            letterSpacing: '-0.02em',
            opacity: interpolate(frame, [HARD + 24, HARD + 36], [0, 1], {
              extrapolateLeft: 'clamp',
              extrapolateRight: 'clamp',
            }),
          }}
        >
          github.com/ZHUOLIN0928/POTags
        </div>
      </AbsoluteFill>
    );
  }

  const burst = Math.min(7, Math.floor(frame / Math.max(1, localBeat(102) - localBeat(101) || 29)));
  const sweep = interpolate(frame, [0, HARD], [-180, 220]);

  return (
    <AbsoluteFill>
      <StudioBackground intensity={1.3} />
      <AbsoluteFill style={{perspective: 1400, overflow: 'hidden'}}>
        {plates.map((src, i) => {
          const lane = i % 4;
          const depth = (i % 5) * 40;
          const appear = i <= burst + 4;
          if (!appear) return null;
          return (
            <Img
              key={`${src}-${i}`}
              src={src}
              style={{
                position: 'absolute',
                width: 420,
                height: 260,
                objectFit: 'cover',
                borderRadius: 16,
                left: 80 + lane * 430 + sweep * (i % 2 === 0 ? 1 : -0.6),
                top: 120 + (i % 3) * 250,
                transform: `rotateY(${-24 + lane * 12}deg) rotateX(${10 - lane * 2}deg) rotateZ(${(i % 2 === 0 ? -1 : 1) * 4}deg) translateZ(${depth}px)`,
                boxShadow: '0 30px 60px rgba(0,0,0,0.5)',
                opacity: 0.95,
              }}
            />
          );
        })}
      </AbsoluteFill>
    </AbsoluteFill>
  );
};
