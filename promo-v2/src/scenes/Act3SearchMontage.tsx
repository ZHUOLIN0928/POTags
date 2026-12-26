import React from 'react';
import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {FloatingCard} from '../components/FloatingCard';
import {KineticTitle} from '../components/KineticTitle';
import {MacWindow} from '../components/MacWindow';
import {SearchPill} from '../components/SearchPill';
import {SliceWipe, sliceProgress} from '../components/SliceWipe';
import {Stage3D} from '../components/StudioBackground';
import {CLIPS, SHOTS} from '../lib/assets';
import {fadeWindow, whip, type Pose} from '../lib/motion';
import {CUES} from '../lib/timing';

type Props = {mediaBase: string};

const NEON_START = 0;
const MOUNTAIN_START = CUES.searchMountain - CUES.searchNeon;
const SPLIT_START = CUES.searchSplit - CUES.searchNeon;
const TRI_START = CUES.searchTri - CUES.searchNeon;
const PUNCH_START = CUES.searchPunch - CUES.searchNeon;

const neonPose: Pose = {rotateX: 10, rotateY: 20, rotateZ: 1.5, translateZ: -20};
const mountainPose: Pose = {rotateX: 10, rotateY: -20, rotateZ: -1, translateZ: -10};
const splitLeft: Pose = {
  rotateX: 8,
  rotateY: 16,
  rotateZ: 0,
  translateZ: -30,
  translateX: -430,
  scale: 0.72,
};
const splitRight: Pose = {
  rotateX: 8,
  rotateY: -16,
  rotateZ: 0,
  translateZ: -30,
  translateX: 430,
  scale: 0.72,
};

export const Act3SearchMontage: React.FC<Props> = ({mediaBase}) => {
  const frame = useCurrentFrame();

  const neonSlice = sliceProgress(frame, 22, 16);
  const mountainSlice = sliceProgress(frame, MOUNTAIN_START + 18, 14);
  const whipMountain = whip(frame, MOUNTAIN_START, 12, 280, 0);
  const whipSplit = whip(frame, SPLIT_START, 10, -240, 0);

  const showNeon = frame < MOUNTAIN_START + 8;
  const showMountain = frame >= MOUNTAIN_START && frame < SPLIT_START + 6;
  const showSplit = frame >= SPLIT_START && frame < TRI_START;
  const showTri = frame >= TRI_START && frame < PUNCH_START + 8;
  const showPunch = frame >= PUNCH_START;

  const query =
    frame < MOUNTAIN_START
      ? 'neon'
      : frame < SPLIT_START
        ? 'mountain'
        : frame < TRI_START
          ? frame < SPLIT_START + 28
            ? 'coffee'
            : 'cat'
          : 'neon';

  const typeStart =
    frame < MOUNTAIN_START
      ? 4
      : frame < SPLIT_START
        ? MOUNTAIN_START + 6
        : SPLIT_START + 4;

  const pillOpacity = showPunch ? 0 : 1;
  const punch1 = fadeWindow(frame, PUNCH_START, 6, PUNCH_START + 70, 10);
  const punch2 = fadeWindow(frame, PUNCH_START + 78, 6, PUNCH_START + 140, 12);

  return (
    <AbsoluteFill>
      <Stage3D perspective={1800}>
        {showNeon ? (
          <>
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchNeon}
              image={SHOTS.search}
              photoIndex={1}
              label="Search neon"
              title="POTags — Search"
              pose={neonPose}
              opacity={1 - mountainSlice}
            />
            <SliceWipe progress={neonSlice}>
              <MacWindow
                mediaBase={mediaBase}
                video={CLIPS.searchNeon}
                image={SHOTS.search}
                photoIndex={2}
                label="Search neon"
                title="POTags — Search"
                pose={neonPose}
              />
            </SliceWipe>
            <FloatingCard
              mediaBase={mediaBase}
              photoIndex={1}
              delay={28}
              pose={{
                rotateX: 10,
                rotateY: -18,
                rotateZ: -4,
                translateZ: 210,
                translateX: -520,
                translateY: 80,
              }}
            />
            <FloatingCard
              mediaBase={mediaBase}
              photoIndex={2}
              delay={34}
              pose={{
                rotateX: 8,
                rotateY: 16,
                rotateZ: 3,
                translateZ: 240,
                translateX: 540,
                translateY: -40,
              }}
            />
            <FloatingCard
              mediaBase={mediaBase}
              photoIndex={3}
              delay={40}
              pose={{
                rotateX: 12,
                rotateY: 8,
                rotateZ: -2,
                translateZ: 180,
                translateX: 420,
                translateY: 220,
              }}
            />
          </>
        ) : null}

        {showMountain ? (
          <>
            <div
              style={{
                position: 'absolute',
                inset: 0,
                transform: `perspective(1800px) rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(0px) translateX(${whipMountain}px)`,
                transformStyle: 'preserve-3d',
              }}
            >
              <SliceWipe progress={mountainSlice} reverse>
                <MacWindow
                  mediaBase={mediaBase}
                  video={CLIPS.searchMountain}
                  image={SHOTS.search}
                  photoIndex={4}
                  label="Search mountain"
                  title="POTags — Search"
                  pose={mountainPose}
                />
              </SliceWipe>
              <FloatingCard
                mediaBase={mediaBase}
                photoIndex={4}
                delay={MOUNTAIN_START + 10}
                pose={{
                  rotateX: 9,
                  rotateY: 20,
                  rotateZ: 3,
                  translateZ: 220,
                  translateX: 530,
                  translateY: 40,
                }}
              />
              <FloatingCard
                mediaBase={mediaBase}
                photoIndex={5}
                delay={MOUNTAIN_START + 16}
                pose={{
                  rotateX: 11,
                  rotateY: -14,
                  rotateZ: -3,
                  translateZ: 190,
                  translateX: -540,
                  translateY: 140,
                }}
              />
              <FloatingCard
                mediaBase={mediaBase}
                photoIndex={6}
                delay={MOUNTAIN_START + 22}
                pose={{
                  rotateX: 7,
                  rotateY: 10,
                  rotateZ: 2,
                  translateZ: 250,
                  translateX: -380,
                  translateY: -180,
                }}
              />
            </div>
          </>
        ) : null}

        {showSplit ? (
          <div
            style={{
              position: 'absolute',
              inset: 0,
              transform: `perspective(1800px) rotateX(0deg) rotateY(0deg) rotateZ(0deg) translateZ(0px) translateX(${whipSplit}px)`,
              transformStyle: 'preserve-3d',
            }}
          >
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchCoffee}
              image={SHOTS.search}
              photoIndex={7}
              label="Coffee"
              title="coffee"
              width={860}
              height={620}
              pose={splitLeft}
              reflection={false}
            />
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchCat}
              image={SHOTS.search}
              photoIndex={9}
              label="Cat"
              title="cat"
              width={860}
              height={620}
              pose={splitRight}
              reflection={false}
            />
            <FloatingCard
              mediaBase={mediaBase}
              photoIndex={7}
              delay={SPLIT_START + 6}
              width={220}
              height={150}
              pose={{
                rotateX: 10,
                rotateY: 18,
                rotateZ: -3,
                translateZ: 230,
                translateX: -500,
                translateY: 150,
              }}
            />
            <FloatingCard
              mediaBase={mediaBase}
              photoIndex={9}
              delay={SPLIT_START + 10}
              width={220}
              height={150}
              pose={{
                rotateX: 10,
                rotateY: -18,
                rotateZ: 3,
                translateZ: 230,
                translateX: 500,
                translateY: 150,
              }}
            />
          </div>
        ) : null}

        {showTri ? (
          <>
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchNeon}
              image={SHOTS.search}
              photoIndex={1}
              label="neon"
              title="neon"
              width={560}
              height={420}
              pose={{
                rotateX: 8,
                rotateY: 18,
                rotateZ: 0,
                translateZ: -20,
                translateX: -560,
                scale: 0.92,
              }}
              reflection={false}
            />
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchMountain}
              image={SHOTS.search}
              photoIndex={4}
              label="mountain"
              title="mountain"
              width={560}
              height={420}
              pose={{
                rotateX: 6,
                rotateY: 0,
                rotateZ: 0,
                translateZ: 30,
                translateX: 0,
                scale: 0.96,
              }}
              reflection={false}
            />
            <MacWindow
              mediaBase={mediaBase}
              video={CLIPS.searchCoffee}
              image={SHOTS.search}
              photoIndex={7}
              label="coffee"
              title="coffee"
              width={560}
              height={420}
              pose={{
                rotateX: 8,
                rotateY: -18,
                rotateZ: 0,
                translateZ: -20,
                translateX: 560,
                scale: 0.92,
              }}
              reflection={false}
            />
          </>
        ) : null}

        {!showPunch ? (
          <SearchPill
            query={query}
            typeStart={typeStart}
            opacity={pillOpacity}
            pose={{
              rotateX: 6,
              rotateY: frame < MOUNTAIN_START ? -8 : 8,
              rotateZ: 0,
              translateZ: 140,
            }}
          />
        ) : null}

        <KineticTitle
          text="Search anything."
          delay={PUNCH_START}
          opacity={punch1}
          size={104}
        />
        <KineticTitle
          text="In milliseconds."
          delay={PUNCH_START + 78}
          opacity={punch2}
          size={104}
          sweep
        />
      </Stage3D>
    </AbsoluteFill>
  );
};
