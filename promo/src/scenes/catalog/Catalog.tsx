import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { OverlapTransition, type SeamMode } from '../../components/MotionPrimitives';
import { EASE_POWER3_IN_OUT, ramp } from '../../lib/motion';
import { SCENES } from '../../timeline';
import { BeatFilesMontage, BeatHints, BeatOpener, BeatRedact, BeatSplit } from './SizzleFirstHalf';
import { BeatAiDecide, BeatBrowserHero, BeatDiffApprove, BeatFork, BeatKaleidoscope, BeatNeverLost } from './SizzleSecondHalf';
import { BEATS } from './timing';

type BeatEntry = {
  range: readonly [number, number];
  enter: SeamMode;
  overlap?: number;
  Component: ({ frame, fps }: { frame: number; fps: number }) => React.JSX.Element;
};

const OVERLAP = 16;

// Vector Ledger for the 60-second sizzle reel:
// Light-to-light beats flow left (`wipe-left`); Beat 1 dives into Beat 2 (`zoom-push`);
// the Space Black privacy beat enters and exits via a calm 28-frame cinema `dissolve`
// so brightness glides smoothly instead of slapping across light/dark polarity.
const SEQUENCE: readonly BeatEntry[] = [
  { range: BEATS.opener, enter: 'wipe-left', Component: BeatOpener },
  { range: BEATS.split, enter: 'zoom-push', Component: BeatSplit },
  { range: BEATS.hints, enter: 'wipe-left', Component: BeatHints },
  { range: BEATS.redact, enter: 'dissolve', overlap: 28, Component: BeatRedact },
  { range: BEATS.filesMontage, enter: 'dissolve', overlap: 28, Component: BeatFilesMontage },
  { range: BEATS.browserHero, enter: 'wipe-left', Component: BeatBrowserHero },
  { range: BEATS.aiDecide, enter: 'wipe-left', Component: BeatAiDecide },
  { range: BEATS.fork, enter: 'wipe-left', Component: BeatFork },
  { range: BEATS.diffApprove, enter: 'wipe-left', Component: BeatDiffApprove },
  { range: BEATS.neverLost, enter: 'wipe-left', Component: BeatNeverLost },
  { range: BEATS.kaleidoscope, enter: 'wipe-left', Component: BeatKaleidoscope },
];

// Full-bleed, zero-chrome keynote sizzle reel with true zero-flash overlapping transitions.
export const FeatureCatalog = () => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();

  // During the 14-frame exit overlap into Scene 5 BentoGrid, hold the final Zshell Pearl
  // frame steady and dissolve gracefully into the shared pearl Backdrop behind BentoGrid.
  if (frame >= SCENES.catalog.duration) {
    const last = SEQUENCE[SEQUENCE.length - 1];
    const LastComponent = last.Component;
    const lastFrame = last.range[1] - last.range[0] - 1;
    const fadeOut = ramp(frame, [SCENES.catalog.duration, SCENES.catalog.duration + 14], [1, 0]);
    return (
      <AbsoluteFill style={{ opacity: fadeOut }}>
        <LastComponent frame={lastFrame} fps={fps} />
      </AbsoluteFill>
    );
  }

  let index = SEQUENCE.findIndex(({ range: [from, to] }) => frame >= from && frame < to);
  if (index === -1) index = SEQUENCE.length - 1;

  const active = SEQUENCE[index];
  const Component = active.Component;
  const local = Math.max(0, frame - active.range[0]);
  const overlap = active.overlap ?? OVERLAP;

  // First beat sweeps in right-to-left over Scene 3 (which remains mounted underneath).
  if (index === 0 && local < overlap) {
    const p = EASE_POWER3_IN_OUT(local / overlap);
    return (
      <AbsoluteFill style={{ overflow: 'hidden' }}>
        <AbsoluteFill
          style={{
            transform: `translateX(${(1 - p) * 1920}px)`,
            boxShadow: local > 0 ? '-32px 0 80px rgba(15, 23, 42, 0.16)' : undefined,
          }}
        >
          <Component frame={local} fps={fps} />
        </AbsoluteFill>
      </AbsoluteFill>
    );
  }

  if (index > 0 && local < overlap) {
    const prev = SEQUENCE[index - 1];
    const PrevComponent = prev.Component;
    const prevLastFrame = prev.range[1] - prev.range[0] - 1;
    return (
      <OverlapTransition
        progress={local / overlap}
        mode={active.enter}
        outgoing={<PrevComponent frame={prevLastFrame} fps={fps} />}
        incoming={<Component frame={local} fps={fps} />}
      />
    );
  }

  return (
    <AbsoluteFill>
      <Component frame={local} fps={fps} />
    </AbsoluteFill>
  );
};
