import React, {useEffect, useState} from 'react';
import {
  AbsoluteFill,
  Audio,
  continueRender,
  delayRender,
  Sequence,
  useCurrentFrame,
} from 'remotion';
import {StudioBackground} from './components/StudioBackground';
import {probeUrl, soundtrackUrl} from './lib/assets';
import {COLORS, FONT} from './lib/theme';
import {ACT, CUES} from './lib/timing';
import {Act1ColdOpen} from './scenes/Act1ColdOpen';
import {Act2HeroReveal} from './scenes/Act2HeroReveal';
import {Act3SearchMontage} from './scenes/Act3SearchMontage';
import {Act4AITags} from './scenes/Act4AITags';
import {Act5Architecture} from './scenes/Act5Architecture';
import {Act6Climax} from './scenes/Act6Climax';

export type PromoProps = {
  mediaBase?: string;
  hasAudio?: boolean;
};

const Soundtrack: React.FC<{enabled: boolean}> = ({enabled}) => {
  const [ok, setOk] = useState(false);
  const [handle] = useState(() =>
    enabled ? delayRender('soundtrack') : null,
  );

  useEffect(() => {
    if (!enabled || handle === null) {
      return;
    }
    let alive = true;
    probeUrl(soundtrackUrl())
      .then((exists) => {
        if (alive) {
          setOk(exists);
        }
      })
      .finally(() => continueRender(handle));
    return () => {
      alive = false;
    };
  }, [enabled, handle]);

  if (!enabled || !ok) {
    return null;
  }
  return <Audio src={soundtrackUrl()} />;
};

export const PromoComposition: React.FC<PromoProps> = ({
  mediaBase = 'media',
  hasAudio = true,
}) => {
  const frame = useCurrentFrame();
  const hardCut = frame >= CUES.hardCut;

  return (
    <AbsoluteFill
      style={{
        backgroundColor: COLORS.obsidian,
        fontFamily: FONT,
        color: COLORS.white,
      }}
    >
      {hardCut ? null : <StudioBackground />}
      <Sequence
        from={ACT.coldOpen.start}
        durationInFrames={ACT.coldOpen.end - ACT.coldOpen.start}
      >
        <Act1ColdOpen mediaBase={mediaBase} />
      </Sequence>
      <Sequence
        from={ACT.hero.start}
        durationInFrames={ACT.hero.end - ACT.hero.start}
      >
        <Act2HeroReveal mediaBase={mediaBase} />
      </Sequence>
      <Sequence
        from={ACT.search.start}
        durationInFrames={ACT.search.end - ACT.search.start}
      >
        <Act3SearchMontage mediaBase={mediaBase} />
      </Sequence>
      <Sequence from={ACT.ai.start} durationInFrames={ACT.ai.end - ACT.ai.start}>
        <Act4AITags mediaBase={mediaBase} />
      </Sequence>
      <Sequence
        from={ACT.architecture.start}
        durationInFrames={ACT.architecture.end - ACT.architecture.start}
      >
        <Act5Architecture mediaBase={mediaBase} />
      </Sequence>
      <Sequence
        from={ACT.climax.start}
        durationInFrames={ACT.climax.end - ACT.climax.start}
      >
        <Act6Climax mediaBase={mediaBase} />
      </Sequence>
      <Soundtrack enabled={hasAudio} />
    </AbsoluteFill>
  );
};
