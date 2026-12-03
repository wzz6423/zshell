import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { BeatStage, type SeamMode } from '../../components/MotionPrimitives';
import { BeatFilesMontage, BeatHints, BeatOpener, BeatRedact, BeatSplit } from './SizzleFirstHalf';
import { BeatAiDecide, BeatBrowserHero, BeatDiffApprove, BeatFork, BeatKaleidoscope, BeatNeverLost } from './SizzleSecondHalf';
import { BEATS } from './timing';

type BeatEntry = {
  range: readonly [number, number];
  enter: SeamMode;
  exit: SeamMode;
  Component: ({ frame, fps }: { frame: number; fps: number }) => React.JSX.Element;
};

// Vector Ledger for the 60-second sizzle reel:
// Default current is LEFT (`cut-left`); Z-push is spent once to dive from the
// title beat into the split workspace, matching exit and entry signs cleanly.
const SEQUENCE: readonly BeatEntry[] = [
  { range: BEATS.opener, enter: 'cut-left', exit: 'zoom-push', Component: BeatOpener },
  { range: BEATS.split, enter: 'zoom-push', exit: 'cut-left', Component: BeatSplit },
  { range: BEATS.hints, enter: 'cut-left', exit: 'cut-left', Component: BeatHints },
  { range: BEATS.redact, enter: 'cut-left', exit: 'cut-left', Component: BeatRedact },
  { range: BEATS.filesMontage, enter: 'cut-left', exit: 'cut-left', Component: BeatFilesMontage },
  { range: BEATS.browserHero, enter: 'cut-left', exit: 'cut-left', Component: BeatBrowserHero },
  { range: BEATS.aiDecide, enter: 'cut-left', exit: 'cut-left', Component: BeatAiDecide },
  { range: BEATS.fork, enter: 'cut-left', exit: 'cut-left', Component: BeatFork },
  { range: BEATS.diffApprove, enter: 'cut-left', exit: 'cut-left', Component: BeatDiffApprove },
  { range: BEATS.neverLost, enter: 'cut-left', exit: 'cut-left', Component: BeatNeverLost },
  { range: BEATS.kaleidoscope, enter: 'cut-left', exit: 'cut-left', Component: BeatKaleidoscope },
];

// Full-bleed, zero-chrome keynote sizzle reel: velocity-matched directional seams
// with zero progress bars or slide counters.
export const FeatureCatalog = () => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();

  const active =
    SEQUENCE.find(({ range: [from, to] }) => frame >= from && frame < to) ??
    SEQUENCE[SEQUENCE.length - 1];
  const Component = active.Component;
  const local = Math.max(0, frame - active.range[0]);
  const duration = active.range[1] - active.range[0];

  return (
    <AbsoluteFill>
      <BeatStage frame={local} duration={duration} enter={active.enter} exit={active.exit}>
        <Component frame={local} fps={fps} />
      </BeatStage>
    </AbsoluteFill>
  );
};
