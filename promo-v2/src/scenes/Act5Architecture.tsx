import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {DataBeam} from '../components/DataBeam';
import {MacWindow} from '../components/MacWindow';
import {SpecCard} from '../components/SpecCard';
import {Stage3D} from '../components/StudioBackground';
import {CLIPS, SHOTS} from '../lib/assets';
import {COLORS, FONT} from '../lib/theme';
import {CUES} from '../lib/timing';

type Props = {mediaBase: string};

const DUAL_START = CUES.dualWindow - CUES.specGrid;

const SPECS = [
  {kicker: 'CLIENT', title: 'Swift 6 + SwiftUI', x: -520, y: -180, ry: 16},
  {kicker: 'DAEMON', title: 'Rust potagsd', x: 0, y: -210, ry: 0},
  {kicker: 'INDEX', title: 'SQLite FTS5', x: 520, y: -180, ry: -16},
  {kicker: 'VISION', title: 'Local ONNX', x: -280, y: 160, ry: 12},
  {kicker: 'AGENTS', title: 'MCP Native', x: 280, y: 160, ry: -12},
];

export const Act5Architecture: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();
  const showDual = frame >= DUAL_START;
  const specOp = interpolate(frame, [DUAL_START - 10, DUAL_START + 8], [1, 0], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const dualIn = interpolate(frame, [DUAL_START, DUAL_START + 28], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const beam = interpolate(frame, [DUAL_START + 16, DUAL_START + 48], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const callout = interpolate(frame, [DUAL_START + 18, DUAL_START + 34], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <Stage3D perspective={1800}>
        {!showDual || specOp > 0.02 ? (
          <div style={{opacity: showDual ? specOp : 1}}>
            {SPECS.map((spec, i) => (
              <SpecCard
                key={spec.title}
                kicker={spec.kicker}
                title={spec.title}
                delay={i * 8}
                pose={{
                  rotateX: 10,
                  rotateY: spec.ry,
                  rotateZ: spec.ry * 0.08,
                  translateZ: 40 + i * 8,
                  translateX: spec.x,
                  translateY: spec.y,
                }}
              />
            ))}
          </div>
        ) : null}

        {showDual ? (
          <>
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.heroGrid}
              image={SHOTS.grid}
              photoIndex={1}
              label="Library"
              title="POTags"
              width={700}
              height={470}
              reflection={false}
              pose={{
                rotateX: 11,
                rotateY: 24,
                rotateZ: -2,
                translateZ: interpolate(dualIn, [0, 1], [-80, 20]),
                translateX: interpolate(dualIn, [0, 1], [-60, -360]),
                translateY: -36,
                scale: 0.88,
              }}
              opacity={dualIn}
            />
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.mcpLive}
              image={SHOTS.mcp}
              photoIndex={13}
              label="MCP live"
              title="POTags MCP"
              width={700}
              height={470}
              reflection={false}
              pose={{
                rotateX: 11,
                rotateY: -24,
                rotateZ: 2,
                translateZ: interpolate(dualIn, [0, 1], [-80, 20]),
                translateX: interpolate(dualIn, [0, 1], [60, 360]),
                translateY: -36,
                scale: 0.88,
              }}
              opacity={dualIn}
            />
            <DataBeam progress={beam} opacity={dualIn} />
            <div
              style={{
                position: 'absolute',
                left: 0,
                right: 0,
                bottom: 78,
                textAlign: 'center',
                opacity: callout,
                transform: `perspective(1800px) rotateX(8deg) rotateY(0deg) rotateZ(0deg) translateZ(180px) translateY(${(1 - callout) * 20}px)`,
                transformStyle: 'preserve-3d',
              }}
            >
              <div
                style={{
                  fontFamily: FONT,
                  fontWeight: 800,
                  letterSpacing: '-0.04em',
                  fontSize: 48,
                  color: COLORS.white,
                  textShadow: '0 10px 40px rgba(0,0,0,0.8)',
                }}
              >
                Built for AI Agents.
              </div>
              <div
                style={{
                  marginTop: 8,
                  fontFamily: FONT,
                  fontWeight: 700,
                  letterSpacing: '-0.04em',
                  fontSize: 26,
                  color: COLORS.accent,
                }}
              >
                Native MCP Server.
              </div>
            </div>
          </>
        ) : null}
      </Stage3D>
    </AbsoluteFill>
  );
};
