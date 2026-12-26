import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {FloatingCard} from '../components/FloatingCard';
import {KineticTitle} from '../components/KineticTitle';
import {MacWindow} from '../components/MacWindow';
import {SearchPill} from '../components/SearchPill';
import {SliceWipe} from '../components/SliceWipe';
import {StudioBackground} from '../components/StudioBackground';
import type {PromoMedia} from '../lib/assets';
import {ACT, beatFrame} from '../lib/timing';

const localBeat = (beat: number) => beatFrame(beat) - ACT.search.start;

export const Act3SearchMontage: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const neonStart = 0;
  const mountainStart = localBeat(38);
  const splitStart = localBeat(44);
  const triStart = localBeat(50);
  const punchStart = localBeat(54);

  const neonSlice = interpolate(frame, [localBeat(33), localBeat(33) + 10], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const mountainSlice = interpolate(frame, [localBeat(39), localBeat(39) + 10], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const whip = interpolate(frame, [mountainStart - 8, mountainStart + 8], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  const neonChars = Math.min(4, Math.max(0, Math.floor((frame - 4) / 3)));
  const mountainChars = Math.min(8, Math.max(0, Math.floor((frame - mountainStart - 4) / 2)));

  const stage = (
    src: string,
    poster: string,
    tilt: {rotateX: number; rotateY: number; rotateZ?: number},
    query: string,
    chars: number,
  ) => (
    <AbsoluteFill
      style={{
        perspective: 1800,
        justifyContent: 'center',
        alignItems: 'center',
      }}
    >
      <MacWindow src={src} poster={poster} tilt={{...tilt, translateZ: -80, scale: 0.98}} />
      <div style={{position: 'absolute', transform: 'translateZ(140px)', marginTop: 280}}>
        <SearchPill query={query} typedChars={chars} />
      </div>
    </AbsoluteFill>
  );

  return (
    <AbsoluteFill>
      <StudioBackground intensity={1.2} />

      {frame < mountainStart ? (
        <>
          {stage(media.heroGrid, media.shotGrid, {rotateX: 10, rotateY: -16, rotateZ: -2}, 'neon', neonChars)}
          <SliceWipe progress={neonSlice}>
            {stage(media.searchNeon, media.shotNeon, {rotateX: 8, rotateY: 18, rotateZ: 1}, 'neon', 4)}
            <FloatingCard src={media.photos[0]} appearAt={localBeat(33) + 4} x={180} y={180} rotateY={-18} />
            <FloatingCard src={media.photos[1]} appearAt={localBeat(33) + 8} x={1460} y={210} rotateY={16} rotateZ={5} />
            <FloatingCard src={media.photos[10]} appearAt={localBeat(33) + 12} x={1380} y={680} rotateY={12} z={220} />
          </SliceWipe>
        </>
      ) : null}

      {frame >= mountainStart && frame < splitStart ? (
        <AbsoluteFill style={{transform: `translateX(${(1 - whip) * -220}px) rotateY(${(1 - whip) * 12}deg)`}}>
          {stage(
            media.searchNeon,
            media.shotNeon,
            {rotateX: 8, rotateY: 18},
            'mountain',
            mountainChars,
          )}
          <SliceWipe progress={mountainSlice} reverse>
            {stage(
              media.searchMountain,
              media.shotMountain,
              {rotateX: 10, rotateY: -20, rotateZ: -1},
              'mountain',
              8,
            )}
            <FloatingCard src={media.photos[3]} appearAt={localBeat(39) + 4} x={160} y={200} rotateY={-14} />
            <FloatingCard src={media.photos[4]} appearAt={localBeat(39) + 8} x={1480} y={240} rotateY={18} />
            <FloatingCard src={media.photos[5]} appearAt={localBeat(39) + 12} x={240} y={700} rotateY={-8} z={210} />
          </SliceWipe>
        </AbsoluteFill>
      ) : null}

      {frame >= splitStart && frame < triStart ? (
        <AbsoluteFill style={{perspective: 1600, perspectiveOrigin: '50% 48%'}}>
          <div
            style={{
              position: 'absolute',
              left: 40,
              top: 150,
              width: 900,
              height: 780,
              display: 'flex',
              justifyContent: 'center',
              alignItems: 'center',
            }}
          >
            <MacWindow
              src={media.searchCoffee}
              poster={media.shotCoffee}
              width={860}
              height={540}
              reflection={false}
              tilt={{rotateX: 8, rotateY: 22, rotateZ: -1, scale: 1}}
            />
            <div style={{position: 'absolute', bottom: 36, transform: 'translateZ(140px) scale(0.82)'}}>
              <SearchPill query="coffee" typedChars={6} />
            </div>
          </div>
          {frame >= localBeat(46) ? (
            <div
              style={{
                position: 'absolute',
                right: 40,
                top: 150,
                width: 900,
                height: 780,
                display: 'flex',
                justifyContent: 'center',
                alignItems: 'center',
              }}
            >
              <MacWindow
                src={media.searchCat}
                poster={media.shotCat}
                width={860}
                height={540}
                reflection={false}
                tilt={{rotateX: 8, rotateY: -22, rotateZ: 1, scale: 1}}
              />
              <div style={{position: 'absolute', bottom: 36, transform: 'translateZ(140px) scale(0.82)'}}>
                <SearchPill query="cat" typedChars={3} />
              </div>
            </div>
          ) : null}
        </AbsoluteFill>
      ) : null}

      {frame >= triStart && frame < punchStart ? (
        <AbsoluteFill
          style={{
            perspective: 1500,
            display: 'flex',
            flexDirection: 'row',
            alignItems: 'center',
            justifyContent: 'center',
            gap: 18,
            padding: '0 36px',
          }}
        >
          {[
            {src: media.searchNeon, poster: media.shotNeon, show: frame >= localBeat(50), ry: 18},
            {src: media.searchMountain, poster: media.shotMountain, show: frame >= localBeat(51), ry: 0},
            {src: media.searchCoffee, poster: media.shotCoffee, show: frame >= localBeat(52), ry: -18},
          ].map((panel) => (
            <div
              key={panel.src}
              style={{
                width: 600,
                height: 720,
                opacity: panel.show ? 1 : 0,
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
              }}
            >
              <MacWindow
                src={panel.src}
                poster={panel.poster}
                width={580}
                height={370}
                reflection={false}
                tilt={{rotateX: 8, rotateY: panel.ry, scale: 1}}
              />
            </div>
          ))}
        </AbsoluteFill>
      ) : null}

      {frame >= punchStart ? (
        <>
          <KineticTitle text="Search anything." appearAt={punchStart} y={-40} />
          {frame >= localBeat(56) ? (
            <KineticTitle text="In milliseconds." appearAt={localBeat(56)} y={70} size={72} />
          ) : null}
        </>
      ) : null}
    </AbsoluteFill>
  );
};
