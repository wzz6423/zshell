import { AbsoluteFill, Html5Audio, Sequence, staticFile } from 'remotion';
import { Backdrop } from './components/Backdrop';
import { Awakening } from './scenes/Awakening';
import { BentoGrid } from './scenes/BentoGrid';
import { Outro } from './scenes/Outro';
import { UnderTheHood } from './scenes/UnderTheHood';
import { Workflow } from './scenes/Workflow';
import { FeatureCatalog } from './scenes/catalog/Catalog';
import { SCENES } from './timeline';

type SfxCue = {
  from: number;
  duration: number;
  file: 'key-tick' | 'whoosh-soft' | 'impact-sub' | 'shutter' | 'chime-ok' | 'scan-sweep';
  volume: number;
};

// Tactile UI & transition micro-SFX cues placed on exact action frames and mixed
// subtly beneath Scott Buckley's Electric Dreams score.
const SFX_CUES: readonly SfxCue[] = [
  // Scene 1: dotfiles collapse convergence
  { from: 156, duration: 24, file: 'whoosh-soft', volume: 0.22 },
  // Scene 2: Return presses for the 3 core workflow automation commands
  { from: 423, duration: 10, file: 'key-tick', volume: 0.26 },
  { from: 618, duration: 10, file: 'key-tick', volume: 0.26 },
  { from: 733, duration: 10, file: 'key-tick', volume: 0.26 },
  // Scene 3: 3D stack tilt on the 14.0s music drop
  { from: 844, duration: 24, file: 'whoosh-soft', volume: 0.24 },
  // Scene 4 Beat 1: stomp opener words
  { from: 1500, duration: 16, file: 'impact-sub', volume: 0.22 },
  { from: 1526, duration: 16, file: 'impact-sub', volume: 0.24 },
  { from: 1552, duration: 16, file: 'impact-sub', volume: 0.22 },
  { from: 1580, duration: 16, file: 'impact-sub', volume: 0.26 },
  // Scene 4 Beat 2: SPLIT doors parting
  { from: 1794, duration: 24, file: 'whoosh-soft', volume: 0.24 },
  // Scene 4 Beat 3: Tab completion accept
  { from: 2178, duration: 10, file: 'key-tick', volume: 0.24 },
  // Scene 4 Beat 4: Local secret redaction spotlight sweep
  { from: 2476, duration: 30, file: 'scan-sweep', volume: 0.24 },
  // Scene 4 Beat 5: Spotlight click & SSH Trash restore
  { from: 2794, duration: 10, file: 'key-tick', volume: 0.24 },
  { from: 3018, duration: 26, file: 'chime-ok', volume: 0.22 },
  // Scene 4 Beat 6: +browser click & screenshot shutter snap
  { from: 3342, duration: 10, file: 'key-tick', volume: 0.26 },
  { from: 3416, duration: 14, file: 'shutter', volume: 0.30 },
  // Scene 4 Beat 7: OversizedCursor clicks Allow -> Approved
  { from: 3772, duration: 26, file: 'chime-ok', volume: 0.24 },
  // Scene 4 Beat 8: Live fork split
  { from: 3968, duration: 24, file: 'whoosh-soft', volume: 0.20 },
  // Scene 4 Beat 9: ⌘S save, whip-pan, and APPROVED. payoff
  { from: 4344, duration: 10, file: 'key-tick', volume: 0.24 },
  { from: 4396, duration: 24, file: 'whoosh-soft', volume: 0.24 },
  { from: 4446, duration: 26, file: 'chime-ok', volume: 0.26 },
  // Scene 4 Beat 10: DONE. notification toast
  { from: 4710, duration: 26, file: 'chime-ok', volume: 0.22 },
  // Scene 6: Outro brew install Return press & final lockup arrival
  { from: 5748, duration: 10, file: 'key-tick', volume: 0.28 },
  { from: 5782, duration: 26, file: 'chime-ok', volume: 0.20 },
];

export const LaunchVideo = () => (
  <AbsoluteFill>
    <Html5Audio src={staticFile('audio/electric-dreams-tour.mp3')} />
    {SFX_CUES.map((cue) => (
      <Sequence key={`${cue.file}-${cue.from}`} from={cue.from} durationInFrames={cue.duration}>
        <Html5Audio src={staticFile(`audio/sfx/${cue.file}.wav`)} volume={cue.volume} />
      </Sequence>
    ))}
    <Backdrop />
    {/* Extend outgoing scenes across the 14-16f seam overlaps so no hard snap or white gap appears. */}
    <Sequence name="1 · The Terminal Awakening" from={SCENES.awakening.from} durationInFrames={SCENES.awakening.duration + 14}>
      <Awakening />
    </Sequence>
    <Sequence name="2 · Speed & Core Workflow" from={SCENES.workflow.from} durationInFrames={SCENES.workflow.duration}>
      <Workflow />
    </Sequence>
    <Sequence name="3 · Under the Hood" from={SCENES.underTheHood.from} durationInFrames={SCENES.underTheHood.duration + 16}>
      <UnderTheHood />
    </Sequence>
    <Sequence name="4 · Complete feature tour" from={SCENES.catalog.from} durationInFrames={SCENES.catalog.duration + 14}>
      <FeatureCatalog />
    </Sequence>
    <Sequence name="5 · Feature Bento Grid" from={SCENES.bentoGrid.from} durationInFrames={SCENES.bentoGrid.duration + 14}>
      <BentoGrid />
    </Sequence>
    <Sequence name="6 · Outro & Get Started" from={SCENES.outro.from} durationInFrames={SCENES.outro.duration}>
      <Outro />
    </Sequence>
  </AbsoluteFill>
);
