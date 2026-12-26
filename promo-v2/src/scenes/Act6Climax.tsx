import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {HeroPhoto} from '../components/MediaFill';
import {KineticTitle} from '../components/KineticTitle';
import {Stage3D} from '../components/StudioBackground';
import {slam} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';
import {CUES} from '../lib/timing';

type Props = {mediaBase: string};

const HARD_CUT = CUES.hardCut - CUES.gallery;

const SHOT_LABELS = [
  {kind: 'photo' as const, index: 1},
  {kind: 'photo' as const, index: 2},
  {kind: 'photo' as const, index: 4},
  {kind: 'photo' as const, index: 7},
  {kind: 'photo' as const, index: 9},
  {kind: 'photo' as const, index: 11},
  {kind: 'photo' as const, index: 12},
  {kind: 'photo' as const, index: 14},
  {kind: 'photo' as const, index: 15},
  {kind: 'photo' as const, index: 16},
];

export const Act6Climax: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();

  if (frame >= HARD_CUT) {
    const slate = frame - HARD_CUT;
    const s = slam(slate, fps, 4);
    const sheen = interpolate(slate, [10, 42], [-30, 140], {
      extrapolateLeft: 'clamp',
      extrapolateRight: 'clamp',
    });
    return (
      <AbsoluteFill style={{backgroundColor: COLORS.obsidian}}>
        <Stage3D>
          <div
            style={{
              position: 'absolute',
              left: 0,
              right: 0,
              top: '38%',
              textAlign: 'center',
              transform: `perspective(1800px) rotateX(${interpolate(s, [0, 1], [16, 0])}deg) rotateY(${interpolate(s, [0, 1], [-8, 0])}deg) rotateZ(0deg) translateZ(${interpolate(s, [0, 1], [-60, 40])}px) scale(${interpolate(s, [0, 1], [1.16, 1])})`,
              transformStyle: 'preserve-3d',
              opacity: interpolate(s, [0, 0.2], [0, 1], {extrapolateRight: 'clamp'}),
            }}
          >
            <div
              style={{
                position: 'relative',
                display: 'inline-block',
                fontFamily: FONT,
                fontWeight: 800,
                letterSpacing: '-0.04em',
                fontSize: 128,
                color: COLORS.white,
              }}
            >
              POTags.
              <div
                style={{
                  position: 'absolute',
                  inset: 0,
                  background: `linear-gradient(105deg, transparent ${sheen - 16}%, rgba(255,255,255,0.9) ${sheen}%, transparent ${sheen + 16}%)`,
                  mixBlendMode: 'screen',
                  backgroundClip: 'text',
                  WebkitBackgroundClip: 'text',
                  color: 'transparent',
                }}
              >
                POTags.
              </div>
            </div>
            <div
              style={{
                marginTop: 22,
                fontFamily: FONT,
                fontWeight: 700,
                letterSpacing: '-0.04em',
                fontSize: 32,
                color: COLORS.mute,
              }}
            >
              Local-first. Instant. Yours.
            </div>
            <div
              style={{
                marginTop: 28,
                fontFamily: FONT,
                fontWeight: 700,
                letterSpacing: '-0.04em',
                fontSize: 22,
                color: COLORS.accent,
              }}
            >
              github.com/ZHUOLIN0928/POTags
            </div>
          </div>
        </Stage3D>
      </AbsoluteFill>
    );
  }

  const burst = Math.floor(frame / 28);
  const burstLocal = frame % 28;
  const fly = interpolate(burstLocal, [0, 28], [180, -220], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <Stage3D perspective={1600} origin="50% 48%">
        {SHOT_LABELS.map((item, i) => {
          const lane = i - 4.5;
          const depth = ((i + burst) % 5) * 70;
          const appear = interpolate(frame, [i * 3, i * 3 + 10], [0, 1], {
            extrapolateLeft: 'clamp',
            extrapolateRight: 'clamp',
          });
          return (
            <div
              key={`${item.index}-${i}`}
              style={{
                position: 'absolute',
                left: '50%',
                top: '50%',
                width: 340,
                height: 220,
                marginLeft: -170,
                marginTop: -110,
                borderRadius: 16,
                overflow: 'hidden',
                border: '1px solid rgba(255,255,255,0.16)',
                boxShadow: '0 24px 60px rgba(0,0,0,0.5)',
                opacity: appear,
                transform: `perspective(1800px) rotateX(${8 + (i % 3)}deg) rotateY(${lane * 9}deg) rotateZ(${lane * 0.6}deg) translateZ(${depth + fly}px) translateX(${lane * 150}px) translateY(${(i % 2 === 0 ? -1 : 1) * 70}px)`,
                transformStyle: 'preserve-3d',
              }}
            >
              <HeroPhoto mediaBase={mediaBase} index={item.index} />
            </div>
          );
        })}
        <KineticTitle text="Every memory. On device." delay={8} size={54} y={390} />
      </Stage3D>
    </AbsoluteFill>
  );
};
