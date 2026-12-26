import React, {useEffect, useState} from 'react';
import {
  AbsoluteFill,
  continueRender,
  delayRender,
  Img,
  OffthreadVideo,
} from 'remotion';
import {
  resolveClip,
  type ResolvedMedia,
  studioTint,
} from '../lib/assets';
import {COLORS, FONT} from '../lib/theme';

type Props = {
  mediaBase: string;
  video?: string;
  image?: string;
  photoIndex?: number;
  label: string;
  tintSeed?: number;
};

const StudioCard: React.FC<{label: string; tint: string}> = ({label, tint}) => (
  <AbsoluteFill
    style={{
      background: `linear-gradient(145deg, ${tint} 0%, #0B0B10 70%)`,
      alignItems: 'center',
      justifyContent: 'center',
      color: COLORS.white,
      fontFamily: FONT,
      fontWeight: 700,
      letterSpacing: '-0.04em',
      fontSize: 42,
    }}
  >
    {label}
  </AbsoluteFill>
);

export const MediaFill: React.FC<Props> = ({
  mediaBase,
  video,
  image,
  photoIndex = 1,
  label,
  tintSeed = 0,
}) => {
  const [resolved, setResolved] = useState<ResolvedMedia | null>(null);
  const [handle] = useState(() => delayRender(`media:${label}`));

  useEffect(() => {
    let alive = true;
    resolveClip({mediaBase, video, image, photoIndex, label, tintSeed})
      .then((media) => {
        if (alive) {
          setResolved(media);
        }
      })
      .finally(() => {
        continueRender(handle);
      });
    return () => {
      alive = false;
    };
  }, [mediaBase, video, image, photoIndex, label, tintSeed, handle]);

  if (!resolved) {
    return <StudioCard label={label} tint={studioTint(tintSeed)} />;
  }

  if (resolved.kind === 'video' && resolved.src) {
    return (
      <AbsoluteFill style={{backgroundColor: '#050507'}}>
        {resolved.fallbackSrc ? (
          <Img
            src={resolved.fallbackSrc}
            style={{width: '100%', height: '100%', objectFit: 'cover'}}
          />
        ) : null}
        <OffthreadVideo
          src={resolved.src}
          muted
          style={{
            width: '100%',
            height: '100%',
            objectFit: 'cover',
            position: 'absolute',
            inset: 0,
          }}
        />
      </AbsoluteFill>
    );
  }

  if (resolved.src) {
    return (
      <Img
        src={resolved.src}
        style={{width: '100%', height: '100%', objectFit: 'cover'}}
      />
    );
  }

  return <StudioCard label={resolved.label} tint={resolved.tint} />;
};

export const HeroPhoto: React.FC<{
  mediaBase: string;
  index: number;
  style?: React.CSSProperties;
}> = ({mediaBase, index, style}) => {
  const [src, setSrc] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  const [handle] = useState(() => delayRender(`hero:${index}`));

  useEffect(() => {
    let alive = true;
    resolveClip({
      mediaBase,
      photoIndex: index,
      label: `Photo ${index}`,
      tintSeed: index,
    })
      .then((media) => {
        if (alive) {
          setSrc(media.src);
        }
      })
      .finally(() => continueRender(handle));
    return () => {
      alive = false;
    };
  }, [mediaBase, index, handle]);

  if (!src || failed) {
    return (
      <div
        style={{
          width: '100%',
          height: '100%',
          background: `linear-gradient(160deg, ${studioTint(index)}, #0B0B10)`,
          ...style,
        }}
      />
    );
  }

  return (
    <Img
      src={src}
      onError={() => setFailed(true)}
      style={{
        width: '100%',
        height: '100%',
        objectFit: 'cover',
        ...style,
      }}
    />
  );
};
