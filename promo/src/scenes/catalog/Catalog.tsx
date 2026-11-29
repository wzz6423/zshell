import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { ramp } from '../../lib/motion';
import { BeatFilesMontage, BeatHints, BeatOpener, BeatRedact, BeatSplit } from './SizzleFirstHalf';
import { BeatAiDecide, BeatBrowserHero, BeatDiffApprove, BeatFork, BeatKaleidoscope, BeatNeverLost } from './SizzleSecondHalf';
import { BEATS, CATALOG_SECONDS } from './timing';

const SEQUENCE = [
  { range: BEATS.opener, Component: BeatOpener },
  { range: BEATS.split, Component: BeatSplit },
  { range: BEATS.hints, Component: BeatHints },
  { range: BEATS.redact, Component: BeatRedact },
  { range: BEATS.filesMontage, Component: BeatFilesMontage },
  { range: BEATS.browserHero, Component: BeatBrowserHero },
  { range: BEATS.aiDecide, Component: BeatAiDecide },
  { range: BEATS.fork, Component: BeatFork },
  { range: BEATS.diffApprove, Component: BeatDiffApprove },
  { range: BEATS.neverLost, Component: BeatNeverLost },
  { range: BEATS.kaleidoscope, Component: BeatKaleidoscope },
] as const;

// Full-bleed, zero-chrome Apple-style sizzle reel: no chapter headers, no
// bottom progress bar, and no slide counters — just hard cuts on the beat.
export const FeatureCatalog = () => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const totalFrames = Math.round(CATALOG_SECONDS * fps);

  const active =
    SEQUENCE.find(({ range: [from, to] }) => frame >= from && frame < to) ??
    SEQUENCE[SEQUENCE.length - 1];
  const Component = active.Component;
  const local = Math.max(0, frame - active.range[0]);

  const edgeOpacity = Math.min(
    ramp(frame, [0, 12]),
    ramp(frame, [totalFrames - 12, totalFrames], [1, 0]),
  );

  return (
    <AbsoluteFill style={{ opacity: edgeOpacity }}>
      <Component frame={local} fps={fps} />
    </AbsoluteFill>
  );
};
