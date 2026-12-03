import type { ReactNode } from 'react';
import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { SceneLabel } from '../components/Hud';
import { AgentIcon, BranchIcon, DiffIcon, GlobeIcon, TerminalIcon } from '../components/Icons';
import { FOOTNOTES } from '../data/product';
import { cutCurveIn, cutCurveOut, during, linear, pop, SPRING } from '../lib/motion';
import { color, type Tone } from '../theme';
import { SCENES } from '../timeline';
import { AgentsCard, BentoCard, ReviewCard, type CardProps } from './BentoCards';
import { AnywhereCard } from './BentoCardsAnywhere';
import { RemoteCard, WorktreeCard } from './BentoCardsExtra';
import { GitCard } from './BentoCardsGit';

type CardSpec = {
  span: number;
  tone: Tone;
  icon: ReactNode;
  en: string;
  zh: string;
  focusWindow: readonly [number, number];
  Body: (props: CardProps) => ReactNode;
};

// Two rows of twelve columns: 5/4/3 over 3/4/5, so no two wide cards stack.
// Each card receives a focusWindow so a whisper-thin BorderBeam guides the eye
// through each live interaction instead of competing for attention at once.
const CARDS: CardSpec[] = [
  { span: 5, tone: 'cyan', icon: <BranchIcon size={24} />, en: 'Git, close at hand', zh: '审阅、暂存、提交、推送', focusWindow: [160, 360], Body: GitCard },
  { span: 4, tone: 'green', icon: <DiffIcon size={24} />, en: 'Review every turn', zh: '逐轮审阅改动', focusWindow: [220, 320], Body: ReviewCard },
  { span: 3, tone: 'amber', icon: <AgentIcon size={24} />, en: 'Agent status', zh: '多智能体协同', focusWindow: [190, 290], Body: AgentsCard },
  { span: 3, tone: 'violet', icon: <BranchIcon size={24} />, en: 'Worktree sessions', zh: 'Worktree 会话', focusWindow: [140, 270], Body: WorktreeCard },
  { span: 4, tone: 'blue', icon: <GlobeIcon size={24} />, en: 'Remote sessions', zh: '远程会话', focusWindow: [305, 430], Body: RemoteCard },
  { span: 5, tone: 'pink', icon: <TerminalIcon size={24} />, en: 'Terminal, anywhere', zh: '随处唤出，跨设备接续', focusWindow: [320, 485], Body: AnywhereCard },
];

export const BentoGrid = () => {
  const rawFrame = useCurrentFrame();
  const tempo = 540 / SCENES.bentoGrid.duration;
  const frame = rawFrame * tempo;
  const fps = useVideoConfig().fps * tempo;
  const chrome = during(frame, 4, 526, 14);
  const seamIn = cutCurveIn(rawFrame, 18, 220, -1);
  const seamOut = cutCurveOut(rawFrame, SCENES.bentoGrid.duration - 14, 14, 220, -1);
  const tx = seamIn.offset + seamOut.offset;
  const opacity = Math.min(seamIn.opacity, seamOut.opacity);
  const blur = Math.max(seamIn.blur, seamOut.blur);

  return (
    <AbsoluteFill
      style={{
        opacity,
        transform: tx !== 0 ? `translateX(${tx}px)` : undefined,
        filter: blur > 0.15 ? `blur(${blur.toFixed(2)}px)` : undefined,
      }}
    >
      <SceneLabel index="05" en="Everything in one window" zh="一个窗口，全部就位" opacity={chrome} />

      <div
        style={{
          position: 'absolute',
          left: 72,
          right: 72,
          top: 112,
          bottom: 102,
          display: 'grid',
          gridTemplateColumns: 'repeat(12, 1fr)',
          gridTemplateRows: '1fr 1fr',
          gap: 22,
        }}
      >
        {CARDS.map(({ Body, focusWindow, ...card }, index) => (
          <BentoCard
            key={card.en}
            {...card}
            frame={rawFrame}
            beamStrength={during(frame, focusWindow[0], focusWindow[1], 24)}
            enter={pop(frame, fps, 8 + index * 8, SPRING.snappy)}
          >
            <Body frame={frame} fps={fps} />
          </BentoCard>
        ))}
      </div>

      <div
        className="font-sans"
        style={{ position: 'absolute', left: 0, right: 0, bottom: 42, display: 'flex', justifyContent: 'center', gap: 44, fontSize: 20 }}
      >
        {FOOTNOTES.map((note, index) => (
          <span key={note.en} style={{ display: 'flex', alignItems: 'baseline', gap: 10, opacity: linear(frame, [74 + index * 9, 94 + index * 9]) * chrome }}>
            <span style={{ fontWeight: 650, color: color.fg }}>{note.en}</span>
            <span style={{ fontSize: 16, color: color.muted }}>{note.zh}</span>
          </span>
        ))}
      </div>
    </AbsoluteFill>
  );
};
