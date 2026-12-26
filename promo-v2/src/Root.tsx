import React from 'react';
import {Composition} from 'remotion';
import {PromoComposition, type PromoProps} from './Composition';
import {DURATION_FRAMES, FPS, HEIGHT, WIDTH} from './lib/timing';

export const RemotionRoot: React.FC = () => {
  return (
    <Composition
      id="POTagsPromoV2"
      component={PromoComposition}
      durationInFrames={DURATION_FRAMES}
      fps={FPS}
      width={WIDTH}
      height={HEIGHT}
      defaultProps={
        {
          mediaBase: 'media',
          hasAudio: true,
        } satisfies PromoProps
      }
    />
  );
};
