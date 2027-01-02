import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {DataBeam} from '../components/DataBeam';
import {KineticTitle} from '../components/KineticTitle';
import {MacWindow} from '../components/MacWindow';
import {SpecCard} from '../components/SpecCard';
import {StudioBackground} from '../components/StudioBackground';
import type {PromoMedia} from '../lib/assets';
import {ACT, beatFrame} from '../lib/timing';

const localBeat = (beat: number) => beatFrame(beat) - ACT.architecture.start;

const SPECS = [
  {title: 'Swift 6 + SwiftUI', subtitle: 'Native macOS client', beat: 83, ry: -18},
  {title: 'Rust potagsd', subtitle: 'BLAKE3 · WAL daemon', beat: 84, ry: -8},
  {title: 'SQLite FTS5', subtitle: 'Instant local recall', beat: 85, ry: 0},
  {title: 'Local ONNX', subtitle: 'SigLIP2 on device', beat: 86, ry: 8},
  {title: 'MCP Native', subtitle: 'stdio agent tools', beat: 87, ry: 18},
];

export const Act5Architecture: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const dualAt = localBeat(90);
  const dual = interpolate(frame, [dualAt, dualAt + 18], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <StudioBackground intensity={1.1} />
      {frame < dualAt ? (
        <AbsoluteFill
          style={{
            justifyContent: 'center',
            alignItems: 'center',
            gap: 22,
            flexDirection: 'row',
            padding: 80,
          }}
        >
          {SPECS.map((spec) =>
            frame >= localBeat(spec.beat) ? (
              <SpecCard
                key={spec.title}
                title={spec.title}
                subtitle={spec.subtitle}
                appearAt={localBeat(spec.beat)}
                rotateY={spec.ry}
              />
            ) : null,
          )}
        </AbsoluteFill>
      ) : (
        <>
          <AbsoluteFill
            style={{
              perspective: 1800,
              justifyContent: 'center',
              alignItems: 'center',
            }}
          >
            <div
              style={{
                display: 'flex',
                gap: 40,
                transformStyle: 'preserve-3d',
                transform: `translateZ(${interpolate(dual, [0, 1], [-80, 0])}px)`,
              }}
            >
              <MacWindow
                src={media.heroGrid}
                poster={media.shotGrid}
                width={820}
                height={520}
                reflection={false}
                tilt={{rotateX: 8, rotateY: 22 * dual, rotateZ: -1, scale: 0.92}}
              />
              <MacWindow
                src={media.mcpLive}
                poster={media.shotMcp}
                width={820}
                height={520}
                reflection={false}
                tilt={{rotateX: 8, rotateY: -22 * dual, rotateZ: 1, scale: 0.92}}
              />
            </div>
          </AbsoluteFill>
          <DataBeam progress={dual} />
          <div style={{position: 'absolute', left: 0, right: 0, bottom: 70}}>
            <KineticTitle text="Built for AI Agents." appearAt={dualAt + 10} size={54} y={-24} />
            <KineticTitle text="Native MCP Server." appearAt={dualAt + 18} size={42} y={36} />
          </div>
        </>
      )}
    </AbsoluteFill>
  );
};
