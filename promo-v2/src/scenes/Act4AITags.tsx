import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {MacWindow} from '../components/MacWindow';
import {Stage3D} from '../components/StudioBackground';
import {TagPill} from '../components/TagPill';
import {CLIPS, SHOTS} from '../lib/assets';
import {mixPose, whip, type Pose} from '../lib/motion';
import {COLORS} from '../lib/theme';
import {CUES} from '../lib/timing';

type Props = {mediaBase: string};

const VIDEO_START = CUES.videoPlayback - CUES.aiTags;

const TAGS: Array<{
  label: string;
  delay: number;
  pose: Pose;
  accent?: boolean;
}> = [
  {
    label: '#TokyoNight',
    delay: 18,
    pose: {rotateX: 8, rotateY: -16, rotateZ: -3, translateZ: 260, translateX: -360, translateY: -210},
  },
  {
    label: '#35mm',
    delay: 26,
    pose: {rotateX: 6, rotateY: 14, rotateZ: 2, translateZ: 270, translateX: 340, translateY: -200},
  },
  {
    label: '#GoldenHour',
    delay: 34,
    pose: {rotateX: 10, rotateY: -10, rotateZ: 3, translateZ: 250, translateX: -340, translateY: 210},
  },
  {
    label: '#OnDeviceONNX',
    delay: 42,
    pose: {rotateX: 7, rotateY: 12, rotateZ: -2, translateZ: 280, translateX: 210, translateY: 210},
    accent: true,
  },
  {
    label: '0ms Cloud Upload',
    delay: 52,
    pose: {rotateX: 4, rotateY: 0, rotateZ: 0, translateZ: 260, translateX: 0, translateY: 280},
    accent: true,
  },
];

export const Act4AITags: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();
  const dolly = interpolate(frame, [0, 90], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const tagsPose = mixPose(
    {rotateX: 6, rotateY: -15, rotateZ: -1, translateZ: -80, scale: 0.92},
    {rotateX: 7, rotateY: -16, rotateZ: -1, translateZ: 24, scale: 1},
    dolly,
  );

  const flip = interpolate(frame, [VIDEO_START, VIDEO_START + 22], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  const whipX = whip(frame, VIDEO_START, 16, 0, 0);
  const showVideo = frame >= VIDEO_START;
  const videoPose: Pose = {
    rotateX: interpolate(flip, [0, 1], [18, 5]),
    rotateY: interpolate(flip, [0, 1], [-70, 14]),
    rotateZ: interpolate(flip, [0, 1], [-6, 1]),
    translateZ: interpolate(flip, [0, 1], [-40, 10]),
    translateX: whipX,
  };

  const lineOp = interpolate(frame, [24, 48], [0, 1], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

  return (
    <AbsoluteFill>
      <Stage3D perspective={1800}>
        {!showVideo ? (
          <>
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.detailTags}
              image={SHOTS.detail}
              photoIndex={11}
              label="Detail tags"
              title="POTags — Detail"
              width={1180}
              height={740}
              pose={tagsPose}
            />
            <svg
              width="1920"
              height="1080"
              viewBox="0 0 1920 1080"
              style={{
                position: 'absolute',
                inset: 0,
                opacity: lineOp,
                transform:
                  'perspective(1800px) rotateX(4deg) rotateY(-6deg) rotateZ(0deg) translateZ(120px)',
                pointerEvents: 'none',
              }}
            >
              <g stroke={COLORS.accent} strokeWidth="1.6" fill="none" opacity="0.75">
                <path d="M 960 540 C 760 420, 620 360, 530 340" />
                <path d="M 960 540 C 1160 400, 1280 350, 1380 330" />
                <path d="M 960 540 C 740 640, 640 700, 560 730" />
                <path d="M 960 540 C 1180 650, 1300 700, 1390 740" />
                <path d="M 960 540 C 960 680, 960 760, 960 820" />
              </g>
            </svg>
            {TAGS.map((tag) => (
              <TagPill
                key={tag.label}
                label={tag.label}
                delay={tag.delay}
                pose={tag.pose}
                accent={tag.accent}
              />
            ))}
          </>
        ) : (
          <MacWindow
            mediaBase={mediaBase}
            video={CLIPS.videoPlayback}
            image={SHOTS.video}
            photoIndex={12}
            label="Video playback"
            title="POTags — Video"
            pose={videoPose}
          />
        )}
      </Stage3D>
    </AbsoluteFill>
  );
};
