import type { ReactNode } from 'react';
import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { Chip, CodeSlice, Meter, SceneLabel } from '../components/Hud';
import { BlockIcon, LockIcon } from '../components/Icons';
import { AnimatedBeam } from '../components/MotionPrimitives';
import { EVENTS_COMMAND, EVENTS_STREAM } from '../data/commands';
import {
  AGENT_KINDS,
  BACKEND_TRAITS,
  BACKENDS,
  BOUNDARY,
  CONFIG_FOCUS_LINE,
  CONFIG_PATH,
  CONFIG_SLICE,
  LAYERS,
  LIMITS,
} from '../data/product';
import { tokenizeJson, tokenizeShell, tokenizeToml } from '../lib/highlight';
import { cutCurveIn, cutCurveOut, during, linear, mix, pop, SPRING } from '../lib/motion';
import { alpha, color } from '../theme';
import { SCENES } from '../timeline';
import { WorkflowWindow } from './Workflow';

const CHAPTERS = [
  { id: 'A', from: 60, to: 250, en: 'One native app, four layers', zh: '一个原生应用，四层结构', label: 'Architecture', layer: null },
  { id: 'B', from: 250, to: 450, en: 'Two GPU backends, one config key', zh: '两个 GPU 终端后端，一行配置切换', label: 'Backends', layer: 2 },
  { id: 'C', from: 450, to: 650, en: 'A boundary agents cannot cross', zh: '智能体无法越过的边界', label: 'Security', layer: 1 },
  { id: 'D', from: 650, to: 840, en: 'Built to be scripted', zh: '为脚本、事件流与 MCP 而生', label: 'Extension', layer: 1 },
] as const;

const PLATE = { width: 1600, height: 880, gap: 300 };
const STACK_SCALE = 0.46;

const Stack = ({ frame, fps, activeLayer }: { frame: number; fps: number; activeLayer: number | null }) => {
  const tilt = pop(frame, fps, 8, SPRING.camera);
  const explode = pop(frame, fps, 48, SPRING.smooth);
  const depth = (index: number) => {
    const base = (1.5 - index) * PLATE.gap * explode;
    const activeLift = activeLayer === index ? 34 * explode : 0;
    return base + activeLift;
  };
  const lit = (index: number) => (activeLayer === null || activeLayer === index ? 1 : 0.34);

  return (
    <AbsoluteFill
      style={{
        alignItems: 'center',
        justifyContent: 'center',
        perspective: 3200,
        transform: `translate(${mix(0, -462, tilt)}px, ${mix(0, 36, tilt)}px) scale(${mix(1, STACK_SCALE, tilt)})`,
      }}
    >
      {/* No opacity or filter on this wrapper: either would flatten the 3D stack. */}
      <div
        style={{
          position: 'relative',
          width: PLATE.width,
          height: PLATE.height,
          transformStyle: 'preserve-3d',
          transform: `rotateX(${50 * tilt}deg) rotateZ(${-24 * tilt}deg)`,
        }}
      >
        {LAYERS.slice(1).map((layer, offset) => {
          const index = offset + 1;
          const isFocused = activeLayer === index;
          return (
            <div
              key={layer.index}
              style={{
                position: 'absolute',
                inset: 0,
                display: 'flex',
                flexDirection: 'column',
                justifyContent: 'flex-end',
                padding: '0 64px 46px',
                borderRadius: 28,
                border: `${isFocused ? 4 : 3}px solid ${alpha(color[layer.tone], isFocused ? 90 : 62)}`,
                backgroundColor: 'rgba(255, 255, 255, 0.94)',
                backgroundImage: `linear-gradient(${alpha(color[layer.tone], isFocused ? 13 : 8)}, ${alpha(color[layer.tone], isFocused ? 20 : 14)}), linear-gradient(${alpha(color[layer.tone], 10)} 2px, transparent 2px), linear-gradient(90deg, ${alpha(color[layer.tone], 10)} 2px, transparent 2px)`,
                backgroundSize: 'auto, 80px 80px, 80px 80px',
                boxShadow: `0 0 ${isFocused ? 110 : 70}px ${alpha(color[layer.tone], (isFocused ? 30 : 18) * lit(index))}`,
                opacity: explode * lit(index),
                transform: `translateZ(${depth(index)}px)`,
              }}
            >
              <div className="font-mono" style={{ fontSize: 44, color: alpha(color[layer.tone], 90) }}>{layer.detail}</div>
              <div className="font-sans" style={{ display: 'flex', alignItems: 'baseline', gap: 30, fontSize: 88, fontWeight: 700, color: color.fg }}>
                <span className="font-mono" style={{ color: color[layer.tone] }}>{layer.index}</span>
                {layer.en}
              </div>
            </div>
          );
        })}

        <div style={{ position: 'absolute', inset: 0, transform: `translateZ(${depth(0)}px)`, opacity: mix(1, lit(0), explode) }}>
          <div
            className="font-sans"
            style={{ position: 'absolute', left: 8, top: -128, display: 'flex', alignItems: 'baseline', gap: 30, fontSize: 88, fontWeight: 700, color: color.fg, opacity: explode }}
          >
            <span className="font-mono" style={{ color: color.cyan }}>{LAYERS[0].index}</span>
            {LAYERS[0].en}
          </div>
          <WorkflowWindow frame={780} fps={fps} cursorFrame={SCENES.workflow.duration - 1} />
          <div style={{ position: 'absolute', inset: 0, borderRadius: 18, border: `3px solid ${alpha(color.cyan, 72 * explode)}` }} />
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Cut-the-Curve leftward transitions between architecture chapters (Vector Law: consistent current).
const Chapter = ({ chapter, frame, children }: { chapter: (typeof CHAPTERS)[number]; frame: number; children: ReactNode }) => {
  if (frame < chapter.from || frame >= chapter.to) return null;
  const local = frame - chapter.from;
  const duration = chapter.to - chapter.from;
  const enter = cutCurveIn(local, 18, 120, -1);
  const exit = cutCurveOut(local, duration - 14, 14, 120, -1);
  const tx = enter.offset + exit.offset;
  const opacity = Math.min(enter.opacity, exit.opacity);
  const blur = Math.max(enter.blur, exit.blur);

  return (
    <div
      style={{
        position: 'absolute',
        left: 1010,
        top: 196,
        width: 838,
        opacity,
        transform: tx !== 0 ? `translateX(${tx}px)` : undefined,
        filter: blur > 0.2 ? `blur(${blur.toFixed(2)}px)` : undefined,
      }}
    >
      <div className="font-sans" style={{ fontSize: 50, fontWeight: 750, letterSpacing: -1.4, lineHeight: 1.12, color: color.fg }}>{chapter.en}</div>
      <div className="font-sans" style={{ marginTop: 10, fontSize: 25, letterSpacing: 1, color: color.muted }}>{chapter.zh}</div>
      <div style={{ marginTop: 32 }}>{children}</div>
    </div>
  );
};

const Architecture = ({ frame, fps }: { frame: number; fps: number }) => (
  <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
    {LAYERS.map((layer, index) => {
      const enter = pop(frame, fps, 80 + index * 12, SPRING.snappy);
      return (
        <div
          key={layer.index}
          style={{
            display: 'flex',
            alignItems: 'center',
            gap: 22,
            padding: '18px 24px',
            borderRadius: 16,
            backgroundColor: 'rgba(255, 255, 255, 0.86)',
            backdropFilter: 'blur(18px) saturate(180%)',
            WebkitBackdropFilter: 'blur(18px) saturate(180%)',
            border: `1px solid ${alpha(color[layer.tone], 34)}`,
            boxShadow: `inset 4px 0 0 ${color[layer.tone]}, 0 14px 36px ${alpha(color.shadow, 7)}`,
            opacity: Math.min(1, enter * 1.5),
            transform: `translateX(${(1 - enter) * 28}px)`,
          }}
        >
          <span className="font-mono" style={{ fontSize: 30, fontWeight: 700, color: color[layer.tone] }}>{layer.index}</span>
          <div>
            <div className="font-sans" style={{ fontSize: 27, fontWeight: 650, color: color.fg }}>
              {layer.en}
              <span style={{ marginLeft: 14, fontSize: 20, fontWeight: 400, color: color.muted }}>{layer.zh}</span>
            </div>
            <div className="font-mono" style={{ marginTop: 4, fontSize: 17, color: color.muted }}>{layer.detail}</div>
          </div>
        </div>
      );
    })}
  </div>
);

const Backends = ({ frame, fps }: { frame: number; fps: number }) => {
  const focus = pop(frame, fps, 322, SPRING.smooth);
  return (
    <>
      <CodeSlice
        title={CONFIG_PATH}
        lines={CONFIG_SLICE.map(tokenizeToml)}
        reveal={(frame - 264) / 8}
        focusLine={CONFIG_FOCUS_LINE}
        focus={focus}
      />
      <div style={{ marginTop: 20, display: 'flex', gap: 16 }}>
        {BACKENDS.map((backend, index) => {
          const enter = pop(frame, fps, 334 + index * 12, SPRING.snappy);
          const chosen = index === 1 ? focus : 1 - focus;
          return (
            <div
              key={backend.name}
              style={{
                flex: 1,
                padding: '16px 20px',
                borderRadius: 16,
                backgroundColor: 'rgba(255, 255, 255, 0.86)',
                backgroundImage: `linear-gradient(145deg, ${alpha(color[backend.tone], mix(3, 12, chosen))}, transparent 75%)`,
                border: `1.5px solid ${alpha(color[backend.tone], mix(22, 65, chosen))}`,
                boxShadow: `0 14px 36px ${alpha(color[backend.tone], 14 * chosen)}`,
                opacity: Math.min(1, enter * 1.5),
                transform: `translateY(${(1 - enter) * 18}px)`,
              }}
            >
              <div className="font-mono" style={{ fontSize: 25, fontWeight: 700, color: color[backend.tone] }}>{backend.name}</div>
              <div className="font-sans" style={{ marginTop: 4, fontSize: 18, color: color.muted }}>
                {backend.note.en} · {backend.note.zh}
              </div>
            </div>
          );
        })}
      </div>
      <div style={{ marginTop: 18, display: 'flex', flexWrap: 'wrap', gap: 10 }}>
        {BACKEND_TRAITS.map((trait, index) => (
          <Chip key={trait} opacity={linear(frame, [364 + index * 6, 376 + index * 6])}>{trait}</Chip>
        ))}
      </div>
    </>
  );
};

const Security = ({ frame, fps }: { frame: number; fps: number }) => {
  const travel = linear(frame, [476, 566]);
  const nodeProgress = travel * (BOUNDARY.chain.length - 1);
  return (
    <>
      <div style={{ position: 'relative' }}>
        <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4, 1fr)', gap: 26, position: 'relative', zIndex: 2 }}>
          {BOUNDARY.chain.map((node, index) => {
            const enter = pop(frame, fps, 464 + index * 9, SPRING.snappy);
            const reached = Math.max(0, Math.min(1, nodeProgress - index + 1));
            const isBoundary = index === BOUNDARY.chain.length - 1;
            const tone = isBoundary ? color.green : color.blue;
            return (
              <div
                key={node.label}
                style={{
                  padding: '16px 15px',
                  borderRadius: 15,
                  backgroundColor: 'rgba(255, 255, 255, 0.90)',
                  backgroundImage: `linear-gradient(150deg, ${alpha(tone, mix(3, 12, reached))}, transparent 78%)`,
                  border: `1.5px solid ${alpha(tone, mix(16, 65, reached))}`,
                  boxShadow: `0 12px 30px ${alpha(tone, 14 * reached)}`,
                  opacity: Math.min(1, enter * 1.5),
                  transform: `translateY(${(1 - enter) * 14}px)`,
                }}
              >
                <div className="font-sans" style={{ display: 'flex', alignItems: 'center', gap: 7, fontSize: 20, fontWeight: 650, color: color.fg }}>
                  {index === 2 ? <LockIcon size={17} color={color.blue} /> : null}
                  {node.label}
                </div>
                <div className="font-mono" style={{ marginTop: 6, fontSize: 13.5, lineHeight: 1.4, color: color.muted }}>{node.sub}</div>
              </div>
            );
          })}
        </div>

        {/* AnimatedBeam data pulses connecting the four boundary hops */}
        <svg width={838} height={96} style={{ position: 'absolute', left: 0, top: 0, pointerEvents: 'none', zIndex: 1 }}>
          {[0, 1, 2].map((hop) => {
            const x1 = 190 + hop * 216;
            const x2 = x1 + 26;
            const hopProg = linear(nodeProgress, [hop, hop + 1]);
            return (
              <AnimatedBeam
                key={hop}
                id={`sec-hop-${hop}`}
                d={`M ${x1} 46 L ${x2} 46`}
                progress={hopProg}
                baseColor={alpha(color.blue, 25)}
                pulseColor={hop === 2 ? color.green : color.blue}
                strokeWidth={3.5}
                pulseLength={450}
              />
            );
          })}
        </svg>
      </div>

      <div style={{ marginTop: 26, display: 'flex', flexDirection: 'column', gap: 12 }}>
        {BOUNDARY.rules.map((rule, index) => {
          const enter = pop(frame, fps, 550 + index * 12, SPRING.snappy);
          return (
            <div
              key={rule.en}
              style={{
                display: 'flex',
                alignItems: 'center',
                gap: 16,
                padding: '14px 20px',
                borderRadius: 14,
                backgroundColor: 'rgba(255, 255, 255, 0.86)',
                backgroundImage: `linear-gradient(90deg, ${alpha(color.red, 8)}, transparent 55%)`,
                border: `1px solid ${alpha(color.red, 26)}`,
                opacity: Math.min(1, enter * 1.5),
                transform: `translateX(${(1 - enter) * 26}px)`,
              }}
            >
              <BlockIcon size={24} color={color.red} />
              <div className="font-sans">
                <div style={{ fontSize: 22, fontWeight: 550, color: color.fg }}>{rule.en}</div>
                <div style={{ marginTop: 2, fontSize: 17, color: color.muted }}>{rule.zh}</div>
              </div>
            </div>
          );
        })}
      </div>
    </>
  );
};

const Extension = ({ frame, fps }: { frame: number; fps: number }) => (
  <>
    <CodeSlice
      title="NDJSON event stream · zshell +events · read-only zshell +mcp"
      lines={[tokenizeShell(EVENTS_COMMAND), ...EVENTS_STREAM.map(tokenizeJson)]}
      reveal={(frame - 662) / 13}
      fontSize={18}
    />
    <div style={{ marginTop: 16, display: 'flex', flexWrap: 'wrap', gap: 8 }}>
      <Chip tone="blue" opacity={linear(frame, [694, 706])}>zshell +mcp</Chip>
      {AGENT_KINDS.map((kind, index) => (
        <Chip key={kind} tone="violet" opacity={linear(frame, [702 + index * 4, 712 + index * 4])}>{kind}</Chip>
      ))}
    </div>
    <div style={{ marginTop: 22, display: 'grid', gridTemplateColumns: '1fr 1fr', gap: '16px 34px' }}>
      {LIMITS.map((limit, index) => (
        <Meter key={limit.label} {...limit} progress={pop(frame, fps, 732 + index * 8, SPRING.smooth)} />
      ))}
    </div>
  </>
);

export const UnderTheHood = () => {
  const rawFrame = useCurrentFrame();
  const tempo = 840 / SCENES.underTheHood.duration;
  const frame = rawFrame * tempo;
  const fps = useVideoConfig().fps * tempo;
  const active = CHAPTERS.find((chapter) => frame >= chapter.from && frame < chapter.to);
  const chrome = during(frame, 40, 822, 16);
  const seamOut = cutCurveOut(rawFrame, SCENES.underTheHood.duration - 14, 14, 220, -1);
  const [architecture, backends, security, extension] = CHAPTERS;

  return (
    <AbsoluteFill
      style={{
        opacity: seamOut.opacity,
        transform: seamOut.offset !== 0 ? `translateX(${seamOut.offset}px)` : undefined,
        filter: seamOut.blur > 0.15 ? `blur(${seamOut.blur.toFixed(2)}px)` : undefined,
      }}
    >
      <Stack frame={frame} fps={fps} activeLayer={active?.layer ?? null} />

      <SceneLabel index="03" en="Under the hood" zh="底层架构" opacity={chrome} />

      <div style={{ position: 'absolute', left: 1010, top: 132, width: 838, display: 'flex', gap: 10, opacity: chrome }}>
        {CHAPTERS.map((chapter) => (
          <div key={chapter.id} style={{ flex: 1 }}>
            <div style={{ height: 3, borderRadius: 999, backgroundColor: alpha(color.fg, 10), overflow: 'hidden' }}>
              <div style={{ width: `${linear(frame, [chapter.from, chapter.to]) * 100}%`, height: '100%', backgroundColor: color.blue }} />
            </div>
            <div
              className="font-mono"
              style={{ marginTop: 9, fontSize: 14, fontWeight: chapter === active ? 700 : 500, letterSpacing: 1.2, color: chapter === active ? color.fg : color.faint }}
            >
              {chapter.id} · {chapter.label.toUpperCase()}
            </div>
          </div>
        ))}
      </div>

      <Chapter chapter={architecture} frame={frame}><Architecture frame={frame} fps={fps} /></Chapter>
      <Chapter chapter={backends} frame={frame}><Backends frame={frame} fps={fps} /></Chapter>
      <Chapter chapter={security} frame={frame}><Security frame={frame} fps={fps} /></Chapter>
      <Chapter chapter={extension} frame={frame}><Extension frame={frame} fps={fps} /></Chapter>
    </AbsoluteFill>
  );
};
