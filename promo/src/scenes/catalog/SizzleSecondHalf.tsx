import { AbsoluteFill } from 'remotion';
import { GlassCard, SilkCanvas } from '../../components/GlassSurface';
import { BellIcon, BranchIcon, GlobeIcon, SearchIcon } from '../../components/Icons';
import { during, mix, pop, ramp, SPRING } from '../../lib/motion';
import { cursorOpacity, typedLength } from '../../lib/typing';
import { alpha } from '../../theme';

type BeatProps = { frame: number; fps: number };

const INK = '#111318';
const MUTED = '#5a6375';
const BLUE = '#0071e3';
const TEAL = '#0891b2';
const VIOLET = '#6d28d9';
const GREEN = '#059669';
const AMBER = '#d97706';
const RED = '#dc2626';

// Beat 6 (1590–2070f / 8s): HERO BREATHE MOMENT — Bright Frosted-Glass "+browser" Telekinesis.
export const BeatBrowserHero = ({ frame, fps }: BeatProps) => {
  const headlineOut = ramp(frame, [62, 86], [1, 0]);
  const stageIn = pop(frame, fps, 68, SPRING.camera);
  const drift = ramp(frame, [72, 480]);

  const query = 'terminal'.slice(0, typedLength('terminal', frame, 168, 224));
  const clicked = frame >= 254;
  const shutter = during(frame, 326, 354, 5);
  const captured = pop(frame, fps, 336, SPRING.snappy);

  const steps = [
    { at: 96, cmd: '+browser navigate http://localhost:3000 --wait' },
    { at: 158, cmd: "+browser fill --selector '#search' --text 'terminal'" },
    { at: 244, cmd: "+browser click --selector '#submit'" },
    { at: 312, cmd: '+browser screenshot --output /tmp/page.png' },
  ];

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2400 }}>
      <SilkCanvas tone="mist" />

      {headlineOut > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: headlineOut,
            transform: `translateY(${(1 - headlineOut) * -54}px)`,
            zIndex: 8,
          }}
        >
          <div style={{ textAlign: 'center' }}>
            <div className="font-sans" style={{ fontSize: 124, fontWeight: 850, letterSpacing: -4.5, color: INK, lineHeight: 1.02 }}>
              Agents drive <span style={{ color: BLUE }}>the web.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 22, fontSize: 34, color: MUTED }}>
              内置项目浏览器 · SSH 端口转发 · 原生内容拦截
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      <AbsoluteFill
        style={{
          padding: '86px 86px 96px',
          display: 'grid',
          gridTemplateColumns: '0.92fr 1.08fr',
          gap: 36,
          alignItems: 'center',
          opacity: ramp(frame, [68, 96]),
          transform: `scale(${mix(0.93, 1.01, stageIn)})`,
        }}
      >
        <div style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          <div className="font-sans" style={{ fontSize: 54, fontWeight: 800, letterSpacing: -1.8, color: INK, lineHeight: 1.12 }}>
            Focus never leaves<br />
            <span style={{ color: BLUE }}>your terminal.</span>
          </div>
          <div className="font-sans" style={{ fontSize: 24, color: MUTED, marginBottom: 10 }}>
            智能体直接操作当前项目浏览器，不抢焦点
          </div>
          {steps.map((s) => {
            const p = pop(frame, fps, s.at, SPRING.snappy);
            return (
              <GlassCard
                key={s.cmd}
                radius={18}
                style={{
                  padding: '18px 22px',
                  opacity: Math.min(1, p * 1.6),
                  transform: `translateX(${(1 - p) * -36}px)`,
                }}
              >
                <div className="font-mono" style={{ fontSize: 20, color: INK }}>
                  <span style={{ color: BLUE, fontWeight: 700 }}>zshell </span>
                  {s.cmd}
                </div>
              </GlassCard>
            );
          })}
        </div>

        <GlassCard
          radius={30}
          style={{
            height: 760,
            transform: `rotateY(${mix(-9, -3, drift)}deg) rotateX(${mix(5, 2, drift)}deg)`,
            display: 'flex',
            flexDirection: 'column',
          }}
        >
          <div style={{ padding: '18px 24px', backgroundColor: 'rgba(255,255,255,0.55)', borderBottom: '1px solid rgba(15,23,42,0.08)', display: 'flex', alignItems: 'center', gap: 14 }}>
            <div style={{ display: 'flex', gap: 8 }}>
              {['#ff5f57', '#febc2e', '#28c840'].map((c) => <span key={c} style={{ width: 12, height: 12, borderRadius: 999, backgroundColor: c }} />)}
            </div>
            <div className="font-mono" style={{ flex: 1, padding: '10px 18px', borderRadius: 12, backgroundColor: 'rgba(255,255,255,0.88)', border: '1px solid rgba(15,23,42,0.07)', fontSize: 20, color: INK, display: 'flex', alignItems: 'center', gap: 10 }}>
              <GlobeIcon size={20} color={BLUE} /> http://localhost:3000
            </div>
            <span className="font-mono" style={{ fontSize: 15, fontWeight: 700, color: GREEN, backgroundColor: alpha(GREEN, 12), padding: '6px 12px', borderRadius: 999 }}>
              EasyList ON
            </span>
          </div>

          <div className="font-sans" style={{ padding: 44, flex: 1 }}>
            <div style={{ fontSize: 54, fontWeight: 850, letterSpacing: -2, color: INK }}>
              {clicked ? 'Workspace ready.' : 'Atlas.'}
            </div>
            <div
              style={{
                marginTop: 28,
                padding: '20px 26px',
                borderRadius: 16,
                border: `2px solid ${query ? BLUE : 'rgba(15,23,42,0.12)'}`,
                backgroundColor: query ? 'rgba(0, 113, 227, 0.05)' : 'rgba(255,255,255,0.85)',
                display: 'flex',
                alignItems: 'center',
                gap: 16,
                fontSize: 30,
              }}
            >
              <SearchIcon size={28} color={query ? BLUE : '#94a3b8'} />
              <span style={{ color: query ? INK : '#94a3b8', fontWeight: 600 }}>{query || 'Find a project'}</span>
              <span style={{ marginLeft: 'auto', padding: '8px 22px', borderRadius: 12, backgroundColor: BLUE, color: '#ffffff', fontSize: 22, fontWeight: 700 }}>
                Search
              </span>
            </div>

            <div style={{ marginTop: 32, display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 20 }}>
              {(clicked ? ['terminal-workspace', 'terminal-docs'] : ['Design system', 'API service']).map((name, i) => (
                <div
                  key={name}
                  style={{
                    padding: 28,
                    borderRadius: 20,
                    backgroundColor: 'rgba(255,255,255,0.78)',
                    border: `1px solid ${clicked ? alpha(BLUE, 30) : 'rgba(15,23,42,0.08)'}`,
                  }}
                >
                  <div style={{ width: 52, height: 6, borderRadius: 99, backgroundColor: i ? VIOLET : TEAL, marginBottom: 16 }} />
                  <div style={{ fontSize: 26, fontWeight: 750, color: INK }}>{name}</div>
                  <div style={{ fontSize: 18, color: MUTED, marginTop: 6 }}>{clicked ? 'Matched via +browser' : 'Active project'}</div>
                </div>
              ))}
            </div>
          </div>

          {captured > 0.02 ? (
            <div
              style={{
                position: 'absolute',
                inset: 18,
                borderRadius: 20,
                border: `2.5px solid ${BLUE}`,
                opacity: captured,
                pointerEvents: 'none',
              }}
            >
              <div className="font-mono" style={{ position: 'absolute', right: 22, bottom: 22, padding: '12px 22px', borderRadius: 14, backgroundColor: INK, color: '#ffffff', fontSize: 21, fontWeight: 700 }}>
                ✓ 1920×1080 CAPTURED
              </div>
            </div>
          ) : null}
        </GlassCard>
      </AbsoluteFill>

      {shutter > 0.01 ? (
        <AbsoluteFill style={{ backgroundColor: '#ffffff', opacity: shutter * 0.65, pointerEvents: 'none', zIndex: 20 }} />
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 7 (2070–2400f / 5.5s): "YOU DECIDE." — crisp Apple minimalist stomp + single frosted glass approval pill.
export const BeatAiDecide = ({ frame, fps }: BeatProps) => {
  const stomp = [
    { from: 0, to: 22, text: 'AGENTS', dark: false, fg: INK },
    { from: 22, to: 44, text: 'RUN', dark: false, fg: INK },
    { from: 44, to: 72, text: 'PARALLEL.', dark: true, fg: '#ffffff' },
    { from: 72, to: 122, text: 'YOU DECIDE.', dark: false, fg: INK },
  ] as const;

  const active = stomp.find((w) => frame >= w.from && frame < w.to);
  if (active) {
    const local = frame - active.from;
    const slam = pop(local, fps, 0, { damping: 20, mass: 0.65, stiffness: 280 });
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <SilkCanvas tone={active.dark ? 'graphite' : 'pearl'} />
        <div
          className="font-sans"
          style={{
            position: 'relative',
            fontSize: active.text.length > 8 ? 174 : 204,
            fontWeight: 900,
            letterSpacing: -6,
            color: active.fg,
            transform: `scale(${mix(1.15, 1, slam)})`,
          }}
        >
          {active.text}
        </div>
      </AbsoluteFill>
    );
  }

  const local = frame - 122;
  const enter = pop(local, fps, 0, SPRING.snappy);
  const press = during(local, 66, 90, 6);
  const approved = pop(local, fps, 80, SPRING.bouncy);
  const queueIn = pop(local, fps, 118, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center' }}>
      <SilkCanvas tone="pearl" />
      <div style={{ position: 'relative', width: 1380, transform: `scale(${mix(0.93, 1, enter)})` }}>
        <GlassCard radius={34} style={{ padding: '54px 62px', display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 36 }}>
          <div>
            <div className="font-mono" style={{ fontSize: 22, fontWeight: 700, color: approved > 0.5 ? GREEN : AMBER }}>
              CLAUDE CODE · ⌘⌥A AGENT PALETTE
            </div>
            <div className="font-sans" style={{ marginTop: 12, fontSize: 48, fontWeight: 800, letterSpacing: -1.5, color: INK }}>
              Allow edit to <span className="font-mono">src/routes.ts</span>?
            </div>
            <div className="font-sans" style={{ marginTop: 10, fontSize: 24, color: MUTED }}>
              人工把关权限审批 · 上下文草稿永不自动提交
            </div>
          </div>

          {approved > 0.5 ? (
            <div
              className="font-sans"
              style={{
                padding: '24px 40px',
                borderRadius: 22,
                backgroundColor: GREEN,
                color: '#ffffff',
                fontSize: 32,
                fontWeight: 800,
                whiteSpace: 'nowrap',
                transform: `scale(${0.88 + approved * 0.12})`,
                boxShadow: '0 18px 40px rgba(5,150,105,0.28)',
              }}
            >
              ✓ Approved
            </div>
          ) : (
            <div style={{ display: 'flex', gap: 16 }}>
              <div
                className="font-sans"
                style={{
                  padding: '24px 48px',
                  borderRadius: 22,
                  backgroundColor: BLUE,
                  color: '#ffffff',
                  fontSize: 32,
                  fontWeight: 800,
                  transform: `scale(${1 - press * 0.08})`,
                  boxShadow: '0 18px 40px rgba(0,113,227,0.28)',
                }}
              >
                Allow
              </div>
              <div className="font-sans" style={{ padding: '24px 36px', borderRadius: 22, backgroundColor: 'rgba(15,23,42,0.06)', color: INK, fontSize: 32, fontWeight: 700 }}>
                Deny
              </div>
            </div>
          )}
        </GlassCard>

        <GlassCard
          dark
          radius={22}
          style={{
            marginTop: 26,
            padding: '24px 38px',
            display: 'flex',
            alignItems: 'center',
            gap: 24,
            opacity: queueIn,
            transform: `translateY(${(1 - queueIn) * 24}px)`,
          }}
        >
          <span className="font-mono" style={{ fontSize: 24, color: '#38bdf8', fontWeight: 800 }}>PROMPT QUEUE · ⌘⇧M</span>
          <span style={{ color: '#64748b' }}>|</span>
          <span className="font-mono" style={{ fontSize: 24, color: '#ffffff' }}>pnpm test</span>
          <span className="font-mono" style={{ fontSize: 24, color: '#34d399', fontWeight: 700, marginLeft: 'auto' }}>→ Dispatched at idle zsh prompt</span>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};

// Beat 8 (2400–2730f / 5.5s): "FORK" — refined Lilac Glass Studio with crisp bezier branch split.
export const BeatFork = ({ frame, fps }: BeatProps) => {
  const beam = ramp(frame, [0, 74]);
  const split = pop(frame, fps, 72, SPRING.camera);
  const report = ramp(frame, [130, 270], [0.15, 1]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <SilkCanvas tone="lilac" />

      <svg width={1920} height={1080} style={{ position: 'absolute', inset: 0 }}>
        <line x1={120} y1={540} x2={120 + 620 * beam} y2={540} stroke={VIOLET} strokeWidth={4} strokeLinecap="round" />
        <path d="M 740 540 C 880 540, 880 320, 1040 320" fill="none" stroke={BLUE} strokeWidth={4} strokeDasharray={520} strokeDashoffset={520 * (1 - split)} />
        <path d="M 740 540 C 880 540, 880 760, 1040 760" fill="none" stroke={VIOLET} strokeWidth={4} strokeDasharray={520} strokeDashoffset={520 * (1 - split)} />
      </svg>

      <div style={{ position: 'absolute', left: 110, top: 186 }}>
        <div className="font-sans" style={{ fontSize: 118, fontWeight: 900, letterSpacing: -4, color: INK, lineHeight: 1 }}>
          Fork<br />
          <span style={{ color: VIOLET }}>live.</span>
        </div>
        <div className="font-sans" style={{ marginTop: 20, fontSize: 28, color: MUTED }}>
          原生会话分叉 · 不改写原线程
        </div>
      </div>

      <GlassCard
        radius={999}
        style={{
          position: 'absolute',
          left: 696,
          top: 496,
          width: 88,
          height: 88,
          display: 'grid',
          placeItems: 'center',
          transform: `scale(${0.6 + split * 0.4})`,
        }}
      >
        <BranchIcon size={40} color={VIOLET} strokeWidth={2.3} />
      </GlassCard>

      <GlassCard
        radius={26}
        style={{
          position: 'absolute',
          left: 1050,
          top: 180,
          width: 760,
          padding: '34px 38px',
          opacity: split,
          transform: `translateX(${(1 - split) * 70}px)`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 18, color: BLUE, fontWeight: 700 }}>ORIGINAL · UNTOUCHED</div>
        <div className="font-sans" style={{ marginTop: 10, fontSize: 34, fontWeight: 750, color: INK }}>Review API routes</div>
        <div className="font-mono" style={{ marginTop: 12, fontSize: 20, color: MUTED }}>Claude Code · ~/src/atlas</div>
      </GlassCard>

      <GlassCard
        radius={26}
        style={{
          position: 'absolute',
          left: 1050,
          top: 580,
          width: 760,
          padding: '34px 38px',
          opacity: split,
          transform: `translateX(${(1 - split) * 70}px)`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 18, color: VIOLET, fontWeight: 700 }}>FORKED PANE · NEW STRATEGY</div>
        <div className="font-mono" style={{ marginTop: 12, fontSize: 24, color: INK }}>› Try streaming error recovery</div>
        <div style={{ marginTop: 22 }}>
          <div className="font-mono" style={{ display: 'flex', justifyContent: 'space-between', fontSize: 18, color: MUTED, marginBottom: 10 }}>
            <span>zshell +agent report --json</span>
            <span style={{ color: GREEN, fontWeight: 700 }}>{Math.round(report * 100)}%</span>
          </div>
          <div style={{ height: 7, borderRadius: 99, backgroundColor: 'rgba(15,23,42,0.08)', overflow: 'hidden' }}>
            <div style={{ width: `${report * 100}%`, height: '100%', backgroundColor: report > 0.96 ? GREEN : VIOLET, borderRadius: 99 }} />
          </div>
        </div>
      </GlassCard>
    </AbsoluteFill>
  );
};

// Beat 9 (2730–3090f / 6s): Macro Frosted-Glass Editable Diff -> Whip-Pan -> Mint Glass APPROVED!
export const BeatDiffApprove = ({ frame, fps }: BeatProps) => {
  const edited = frame >= 64;
  const saved = pop(frame, fps, 118, SPRING.snappy);
  const whip = pop(frame, fps, 168, SPRING.camera);
  const approved = pop(frame, fps, 232, SPRING.bouncy);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${-whip * 1920}px)` }}>
        <div style={{ width: 1680 }}>
          <div className="font-mono" style={{ fontSize: 22, color: BLUE, fontWeight: 700, marginBottom: 20, letterSpacing: 2 }}>
            LIVE EDITABLE DIFF · SRC/SESSION.TS
          </div>
          <GlassCard radius={30}>
            <div className="font-mono" style={{ fontSize: 38, lineHeight: 2.0, color: INK }}>
              <div style={{ padding: '12px 42px', color: MUTED }}>42  function reconnect() {'{'}</div>
              <div style={{ padding: '12px 42px', backgroundColor: alpha(RED, 9), color: RED, textDecoration: edited ? 'line-through' : 'none', opacity: edited ? 0.45 : 1 }}>
                43 -  resetScrollback();
              </div>
              <div style={{ padding: '14px 42px', backgroundColor: alpha(GREEN, 10), color: GREEN, fontWeight: 700 }}>
                43 +  {edited ? 'restoreScrollback({ keepHistory: true });' : 'restoreScrollback();'}
                <span style={{ display: 'inline-block', width: 5, height: 40, marginLeft: 6, verticalAlign: 'text-bottom', backgroundColor: GREEN, opacity: cursorOpacity(frame, false) }} />
              </div>
              <div style={{ padding: '12px 42px', color: MUTED }}>44  attachTerminal();</div>
            </div>
          </GlassCard>

          <div style={{ marginTop: 34, display: 'flex', alignItems: 'center', gap: 22 }}>
            <span className="font-mono" style={{ padding: '12px 24px', borderRadius: 14, backgroundColor: BLUE, color: '#ffffff', fontSize: 26, fontWeight: 800 }}>⌘S</span>
            <span className="font-sans" style={{ fontSize: 34, fontWeight: 700, color: INK, opacity: saved }}>
              Saved directly to working tree.
            </span>
          </div>
        </div>
      </AbsoluteFill>

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${(1 - whip) * 1920}px)` }}>
        <SilkCanvas tone="mint" />
        <div style={{ position: 'relative', textAlign: 'center', maxWidth: 1400 }}>
          <div className="font-mono" style={{ fontSize: 26, color: GREEN, fontWeight: 700, letterSpacing: 2 }}>
            GITHUB PULL REQUEST #128 · FEAT/RECONNECT
          </div>
          <div
            className="font-sans"
            style={{
              marginTop: 26,
              fontSize: 184,
              fontWeight: 900,
              letterSpacing: -6,
              color: INK,
              lineHeight: 1,
              transform: `scale(${mix(1.2, 1, approved)})`,
            }}
          >
            APPROVED<span style={{ color: GREEN }}>.</span>
          </div>
          <div className="font-sans" style={{ marginTop: 28, fontSize: 32, color: MUTED }}>
            在 Diff 旁直接回复讨论、提交审查 · 安全删除分支自动备份
          </div>
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

// Beat 10 (3090–3330f / 4s): "NEVER LOST." — 3 rapid 1.33s airy glass beats (1 graphite contrast).
export const BeatNeverLost = ({ frame, fps }: BeatProps) => {
  if (frame < 80) {
    const slam = pop(frame, fps, 0, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <SilkCanvas tone="graphite" />
        <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(1.1, 1, slam)})` }}>
          <div className="font-sans" style={{ fontSize: 128, fontWeight: 850, letterSpacing: -4, color: '#ffffff', lineHeight: 1.04 }}>
            Quit. Reopen.<br />
            <span style={{ color: '#38bdf8' }}>Still alive.</span>
          </div>
          <div className="font-mono" style={{ marginTop: 32, fontSize: 30, color: '#34d399' }}>
            ● PID 3421 RECONNECTED · ZERO INTERRUPTED BUILDS
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  if (frame < 160) {
    const local = frame - 80;
    const progress = ramp(local, [0, 44]);
    const toast = pop(local, fps, 42, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center' }}>
        <SilkCanvas tone="pearl" />
        <div style={{ position: 'absolute', left: 0, right: 0, top: 0, height: 10, backgroundColor: 'rgba(15,23,42,0.06)' }}>
          <div style={{ width: `${progress * 100}%`, height: '100%', backgroundColor: progress > 0.96 ? GREEN : BLUE }} />
        </div>
        <div style={{ position: 'relative', textAlign: 'center' }}>
          <div className="font-mono" style={{ fontSize: 24, fontWeight: 700, letterSpacing: 2.5, color: GREEN, marginBottom: 14 }}>
            OSC 9;4 PROGRESS · NEXT-COMMAND ALERT
          </div>
          <div className="font-sans" style={{ fontSize: 156, fontWeight: 900, letterSpacing: -5, color: INK, lineHeight: 1 }}>
            DONE<span style={{ color: GREEN }}>.</span>
          </div>
          <div className="font-sans" style={{ marginTop: 18, fontSize: 30, color: MUTED }}>
            单次命令完成提醒 · 点击通知直达分屏
          </div>
          <GlassCard
            radius={24}
            style={{
              marginTop: 36,
              display: 'inline-flex',
              alignItems: 'center',
              gap: 18,
              padding: '22px 38px',
              opacity: toast,
              transform: `translateY(${(1 - toast) * 24}px)`,
            }}
          >
            <BellIcon size={30} color={GREEN} />
            <span className="font-sans" style={{ fontSize: 28, fontWeight: 700, color: INK }}>bun run build finished · 32s · Exit 0</span>
          </GlassCard>
        </div>
      </AbsoluteFill>
    );
  }

  const local = frame - 160;
  const flip = pop(local, fps, 24, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone={flip > 0.5 ? 'lilac' : 'mist'} />
      <div style={{ position: 'relative', textAlign: 'center' }}>
        <div className="font-mono" style={{ fontSize: 26, color: flip > 0.5 ? VIOLET : BLUE, fontWeight: 700, letterSpacing: 2 }}>
          MATCH: */SRC/ATLAS* · ZSH
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 120, fontWeight: 900, letterSpacing: -4, color: INK }}>
          Auto Profiles.
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: MUTED }}>
          按目录与程序自动切换主题、光标与环境变量
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 11 (3330–3600f / 4.5s): Refined Theme Showcase Finale -> seamless glass handoff into BentoGrid.
export const BeatKaleidoscope = ({ frame, fps }: BeatProps) => {
  const worlds = [
    { name: 'Catppuccin Latte', bg: '#eff1f5', fg: '#4c4f69', accent: '#8839ef', dark: false, cursor: 'bar' as const },
    { name: 'PaperColor Light', bg: '#fffef8', fg: '#262626', accent: '#0087af', dark: false, cursor: 'block' as const },
    { name: 'Catppuccin Mocha', bg: '#181825', fg: '#cdd6f4', accent: '#cba6f7', dark: true, cursor: 'underline' as const },
    { name: 'Zshell Pearl Glass', bg: '#f4f6fb', fg: '#111318', accent: '#0071e3', dark: false, cursor: 'bar' as const },
  ];

  const index = Math.min(worlds.length - 1, Math.floor(frame / 62));
  const world = worlds[index];
  const local = frame - index * 62;
  const popIn = pop(local, fps, 0, { damping: 22, mass: 0.7, stiffness: 250 });
  const fadeToBento = ramp(frame, [242, 270], [1, 0]);

  return (
    <AbsoluteFill style={{ backgroundColor: world.bg, alignItems: 'center', justifyContent: 'center', overflow: 'hidden', opacity: fadeToBento }}>
      <GlassCard
        dark={world.dark}
        radius={34}
        style={{
          padding: '64px 86px',
          textAlign: 'center',
          transform: `scale(${mix(0.95, 1.01, popIn)})`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 24, fontWeight: 700, letterSpacing: 3, color: world.accent }}>
          {world.name.toUpperCase()} · JETBRAINS MONO + PINGFANG SC
        </div>
        <div
          className="font-mono"
          style={{
            marginTop: 28,
            fontSize: 78,
            fontWeight: 700,
            letterSpacing: -2,
            color: world.fg,
            fontVariantLigatures: 'normal',
            fontFeatureSettings: '"liga" 1, "calt" 1, "zero" 1',
          }}
        >
          ready !== null =&gt; ship()
          <span
            style={{
              display: 'inline-block',
              marginLeft: 10,
              verticalAlign: 'text-bottom',
              width: world.cursor === 'bar' ? 7 : 42,
              height: world.cursor === 'underline' ? 7 : 78,
              backgroundColor: world.accent,
            }}
          />
        </div>
        <div className="font-sans" style={{ marginTop: 28, fontSize: 36, fontWeight: 650, color: world.fg, opacity: 0.8 }}>
          实时主题 · 参数化快捷命令 · 17 种语言 · 原生 macOS 权限助手
        </div>
      </GlassCard>
    </AbsoluteFill>
  );
};
