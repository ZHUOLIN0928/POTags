import React from 'react';
import {AbsoluteFill, Audio, Sequence} from 'remotion';
import {resolveMedia} from './lib/assets';
import {ACT, DURATION_FRAMES} from './lib/timing';
import {Act1ColdOpen} from './scenes/Act1ColdOpen';
import {Act2HeroReveal} from './scenes/Act2HeroReveal';
import {Act3SearchMontage} from './scenes/Act3SearchMontage';
import {Act4AITags} from './scenes/Act4AITags';
import {Act5Architecture} from './scenes/Act5Architecture';
import {Act6Climax} from './scenes/Act6Climax';

export const PromoComposition: React.FC<{hasAudio?: boolean}> = ({hasAudio = true}) => {
  const media = resolveMedia();
  return (
    <AbsoluteFill style={{backgroundColor: '#050507'}}>
      {hasAudio ? <Audio src={media.soundtrack} /> : null}
      <Sequence from={ACT.coldOpen.start} durationInFrames={ACT.hero.start - ACT.coldOpen.start}>
        <Act1ColdOpen media={media} />
      </Sequence>
      <Sequence from={ACT.hero.start} durationInFrames={ACT.search.start - ACT.hero.start}>
        <Act2HeroReveal media={media} />
      </Sequence>
      <Sequence from={ACT.search.start} durationInFrames={ACT.ai.start - ACT.search.start}>
        <Act3SearchMontage media={media} />
      </Sequence>
      <Sequence from={ACT.ai.start} durationInFrames={ACT.architecture.start - ACT.ai.start}>
        <Act4AITags media={media} />
      </Sequence>
      <Sequence from={ACT.architecture.start} durationInFrames={ACT.climax.start - ACT.architecture.start}>
        <Act5Architecture media={media} />
      </Sequence>
      <Sequence from={ACT.climax.start} durationInFrames={DURATION_FRAMES - ACT.climax.start}>
        <Act6Climax media={media} />
      </Sequence>
    </AbsoluteFill>
  );
};
