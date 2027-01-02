import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {MacWindow} from '../components/MacWindow';
import {StudioBackground} from '../components/StudioBackground';
import {TagPill} from '../components/TagPill';
import type {PromoMedia} from '../lib/assets';
import {ACT, beatFrame} from '../lib/timing';

const localBeat = (beat: number) => beatFrame(beat) - ACT.ai.start;

export const Act4AITags: React.FC<{media: PromoMedia}> = ({media}) => {
  const frame = useCurrentFrame();
  const flipAt = localBeat(70);
  const dolly = interpolate(frame, [0, flipAt], [0, 1], {extrapolateRight: 'clamp'});
  const flip = interpolate(frame, [flipAt, flipAt + 16], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const showingVideo = frame >= flipAt + 8;

  const tags = [
    {label: '#TokyoNight', x: 180, y: 220, beat: 61},
    {label: '#35mm', x: 1480, y: 260, beat: 62},
    {label: '#GoldenHour', x: 220, y: 760, beat: 63},
    {label: '#OnDeviceONNX', x: 1380, y: 720, beat: 64},
    {label: '0ms Cloud Upload', x: 760, y: 140, beat: 65},
  ];

  return (
    <AbsoluteFill>
      <StudioBackground />
      <AbsoluteFill
        style={{
          perspective: 1800,
          justifyContent: 'center',
          alignItems: 'center',
        }}
      >
        <div
          style={{
            transform: `translateZ(${interpolate(dolly, [0, 1], [-40, 80])}px) rotateY(${interpolate(flip, [0, 1], [0, 180])}deg)`,
            transformStyle: 'preserve-3d',
          }}
        >
          {!showingVideo ? (
            <MacWindow
              src={media.detailTags}
              poster={media.shotDetail}
              tilt={{
                rotateX: interpolate(dolly, [0, 1], [10, 6]),
                rotateY: interpolate(dolly, [0, 1], [-22, -15]),
                translateZ: 0,
              }}
            />
          ) : (
            <MacWindow
              src={media.videoPlayback}
              poster={media.shotVideo}
              tilt={{rotateX: 5, rotateY: 14, rotateZ: 1}}
            />
          )}
        </div>
        {!showingVideo
          ? tags.map((tag) => (
              <TagPill
                key={tag.label}
                label={tag.label}
                appearAt={localBeat(tag.beat)}
                x={tag.x}
                y={tag.y}
              />
            ))
          : null}
        {!showingVideo ? (
          <svg width="1920" height="1080" style={{position: 'absolute', inset: 0, opacity: 0.55}}>
            {tags.map((tag) => (
              <line
                key={tag.label}
                x1={960}
                y1={540}
                x2={tag.x + 40}
                y2={tag.y + 18}
                stroke="rgba(90,150,255,0.55)"
                strokeWidth="1.5"
              />
            ))}
          </svg>
        ) : null}
      </AbsoluteFill>
    </AbsoluteFill>
  );
};
