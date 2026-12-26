import React from 'react';
import {AbsoluteFill, Img, interpolate, useCurrentFrame} from 'remotion';
import {KineticTitle} from '../components/KineticTitle';
import {StudioBackground} from '../components/StudioBackground';
import type {PromoMedia} from '../lib/assets';
import {beatFrame} from '../lib/timing';

export const Act1ColdOpen: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const flash = frame >= beatFrame(7) && frame < beatFrame(9);
  const flashFlip = Math.floor((frame - beatFrame(7)) / 2) % 2 === 0;
  const showMemories = frame < beatFrame(3);
  const showCloud = frame >= beatFrame(3) && frame < beatFrame(5);
  const showRecall = frame >= beatFrame(5) && frame < beatFrame(7);
  const showMeet = frame >= beatFrame(9);
  const whip = interpolate(frame, [beatFrame(3) - 4, beatFrame(3) + 6], [80, 0], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <StudioBackground />
      {showMemories ? <KineticTitle text="100,000+ memories." appearAt={beatFrame(1)} /> : null}
      {showCloud ? (
        <AbsoluteFill style={{transform: `translateX(${whip}px)`}}>
          <KineticTitle text="Zero cloud." appearAt={beatFrame(3)} />
        </AbsoluteFill>
      ) : null}
      {showRecall ? <KineticTitle text="Instant recall." appearAt={beatFrame(5)} /> : null}

      {flash && (
        <AbsoluteFill style={{perspective: 1400, overflow: 'hidden'}}>
          <div
            style={{
              position: 'absolute',
              inset: -80,
              display: 'grid',
              gridTemplateColumns: 'repeat(4, 1fr)',
              gap: 16,
              transform: `rotateY(${flashFlip ? -28 : 26}deg) rotateX(${flashFlip ? 16 : 12}deg) rotateZ(${flashFlip ? -8 : 7}deg) translateX(${flashFlip ? -80 : 90}px) scale(1.15)`,
              transformStyle: 'preserve-3d',
            }}
          >
            {media.photos.slice(flashFlip ? 0 : 4, flashFlip ? 8 : 12).map((src, i) => (
              <Img
                key={src}
                src={src}
                style={{
                  width: '100%',
                  height: 240,
                  objectFit: 'cover',
                  borderRadius: 12,
                  transform: `translateZ(${(i % 3) * 40}px)`,
                }}
              />
            ))}
          </div>
          <AbsoluteFill
            style={{
              background: frame % 4 < 2 ? 'rgba(255,255,255,0.07)' : 'rgba(5,5,7,0.02)',
            }}
          />
        </AbsoluteFill>
      )}

      {showMeet ? (
        <KineticTitle text="Meet POTags." appearAt={beatFrame(9)} size={108} sheen />
      ) : null}
    </AbsoluteFill>
  );
};
