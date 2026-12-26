import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {HeroPhoto} from '../components/MediaFill';
import {KineticTitle} from '../components/KineticTitle';
import {Stage3D} from '../components/StudioBackground';
import {fadeWindow, whip} from '../lib/motion';
import {COLORS, FONT} from '../lib/theme';
import {CUES} from '../lib/timing';

type Props = {mediaBase: string};

const PhotoGrid3D: React.FC<{
  mediaBase: string;
  tiltY: number;
  tiltX: number;
  sweep: number;
  opacity: number;
}> = ({mediaBase, tiltY, tiltX, sweep, opacity}) => {
  const cells = Array.from({length: 12}, (_, i) => i + 1);
  return (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top: '50%',
        width: 1180,
        height: 760,
        marginLeft: -590,
        marginTop: -380,
        display: 'grid',
        gridTemplateColumns: 'repeat(4, 1fr)',
        gap: 14,
        transform: `perspective(1800px) rotateX(${tiltX}deg) rotateY(${tiltY}deg) rotateZ(-8deg) translateZ(-40px) translateX(${sweep}px)`,
        transformStyle: 'preserve-3d',
        opacity,
      }}
    >
      {cells.map((n) => (
        <div
          key={n}
          style={{
            borderRadius: 12,
            overflow: 'hidden',
            transform: `rotateX(0deg) rotateY(${(n % 4) * 3 - 4}deg) rotateZ(0deg) translateZ(${(n % 3) * 28}px)`,
            boxShadow: '0 16px 40px rgba(0,0,0,0.45)',
            border: '1px solid rgba(255,255,255,0.12)',
          }}
        >
          <HeroPhoto mediaBase={mediaBase} index={n} />
        </div>
      ))}
    </div>
  );
};

export const Act1ColdOpen: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();

  const memoriesOp = fadeWindow(frame, CUES.memories, 6, CUES.zeroCloud - 8, 8);
  const cloudOp = fadeWindow(frame, CUES.zeroCloud, 4, CUES.instantRecall - 8, 8);
  const recallOp = fadeWindow(frame, CUES.instantRecall, 5, CUES.flashSlices - 6, 8);
  const meetOp = fadeWindow(frame, CUES.meet, 6, 330, 12);

  const whipCloud = whip(frame, CUES.zeroCloud, 10, 220, 0);
  const whipOut = whip(frame, CUES.zeroCloud + 18, 10, 0, -260);

  const inFlash = frame >= CUES.flashSlices && frame < CUES.meet;
  const flashLocal = frame - CUES.flashSlices;
  const slice = Math.floor(flashLocal / 2);
  const flashOn = inFlash && flashLocal % 2 === 0;
  const gridSweep = interpolate(flashLocal, [0, 56], [-420, 420], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <Stage3D>
        {inFlash ? (
          <PhotoGrid3D
            mediaBase={mediaBase}
            tiltY={slice % 2 === 0 ? -22 : 18}
            tiltX={slice % 2 === 0 ? 12 : 8}
            sweep={gridSweep}
            opacity={flashOn ? 1 : 0.78}
          />
        ) : null}

        {frame < CUES.flashSlices ? (
          <div
            style={{
              position: 'absolute',
              left: '50%',
              top: '58%',
              width: 920,
              height: 520,
              marginLeft: -460,
              marginTop: -260,
              opacity: 0.22,
              transform:
                'perspective(1800px) rotateX(16deg) rotateY(-18deg) rotateZ(-3deg) translateZ(-160px)',
              transformStyle: 'preserve-3d',
              display: 'grid',
              gridTemplateColumns: 'repeat(4, 1fr)',
              gap: 10,
            }}
          >
            {Array.from({length: 8}, (_, i) => (
              <div
                key={i}
                style={{
                  borderRadius: 10,
                  overflow: 'hidden',
                  transform: `rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(${i * 12}px)`,
                }}
              >
                <HeroPhoto mediaBase={mediaBase} index={i + 1} />
              </div>
            ))}
          </div>
        ) : null}

        <KineticTitle
          text="100,000+ memories."
          delay={CUES.memories}
          opacity={memoriesOp}
          size={96}
        />
        <KineticTitle
          text="Zero cloud."
          delay={CUES.zeroCloud}
          opacity={cloudOp}
          size={112}
          whipX={whipCloud + whipOut}
        />
        <KineticTitle
          text="Instant recall."
          delay={CUES.instantRecall}
          opacity={recallOp}
          size={108}
        />
        <KineticTitle
          text="Meet POTags."
          delay={CUES.meet}
          opacity={meetOp}
          size={120}
          sweep
        />
      </Stage3D>
      {inFlash && flashOn ? (
        <AbsoluteFill
          style={{
            background:
              slice % 3 === 0
                ? 'rgba(47,107,255,0.10)'
                : 'rgba(255,255,255,0.06)',
            mixBlendMode: 'screen',
          }}
        />
      ) : null}
      <div
        style={{
          position: 'absolute',
          left: 72,
          bottom: 56,
          fontFamily: FONT,
          fontWeight: 700,
          letterSpacing: '-0.04em',
          fontSize: 18,
          color: COLORS.mute,
          opacity: frame < CUES.meet ? 0.8 : 0,
        }}
      >
        Local-first photo library
      </div>
    </AbsoluteFill>
  );
};
