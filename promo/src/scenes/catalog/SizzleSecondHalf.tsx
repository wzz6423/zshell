import { AbsoluteFill } from 'remotion';
import { BellIcon, BranchIcon, GlobeIcon, SearchIcon } from '../../components/Icons';
import { AnamorphicFlare, AuroraField, SpecularSweep } from '../../components/StudioLights';
import { during, mix, pop, ramp, SPRING } from '../../lib/motion';
import { cursorOpacity, typedLength } from '../../lib/typing';
import { alpha } from '../../theme';

type BeatProps = { frame: number; fps: number };

const DARK = '#05070e';
const DARK_CARD = 'rgba(12, 18, 32, 0.88)';
const CYAN = '#22d3ee';
const BLUE = '#4f8bff';
const VIOLET = '#a78bfa';
const GREEN = '#34d399';
const AMBER = '#fbbf24';
const RED = '#fb7185';
const PINK = '#f472b6';

// Beat 6 (1590–2070f / 8s): HERO BREATHE MOMENT — "+browser" Live Telekinesis
// bathed in volumetric cyan/sapphire studio light + full-screen shutter flash.
export const BeatBrowserHero = ({ frame, fps }: BeatProps) => {
  const headlineOut = ramp(frame, [62, 86], [1, 0]);
  const stageIn = pop(frame, fps, 68, SPRING.camera);
  const drift = ramp(frame, [72, 480]);

  const query = 'terminal'.slice(0, typedLength('terminal', frame, 168, 224));
  const clicked = frame >= 254;
  const shutter = during(frame, 326, 356, 5);
  const captured = pop(frame, fps, 336, SPRING.snappy);

  const steps = [
    { at: 96, cmd: '+browser navigate http://localhost:3000 --wait' },
    { at: 158, cmd: "+browser fill --selector '#search' --text 'terminal'" },
    { at: 244, cmd: "+browser click --selector '#submit'" },
    { at: 312, cmd: '+browser screenshot --output /tmp/page.png' },
  ];

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2400 }}>
      <AuroraField frame={frame + 1500} fps={fps} palette={[CYAN, BLUE, VIOLET]} intensity={1.3} />

      {headlineOut > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: headlineOut,
            transform: `translateY(${(1 - headlineOut) * -60}px)`,
            zIndex: 8,
          }}
        >
          <AnamorphicFlare color={CYAN} top="48%" opacity={headlineOut * 0.9} width={1820} />
          <div style={{ position: 'relative', textAlign: 'center' }}>
            <div className="font-sans" style={{ fontSize: 128, fontWeight: 900, letterSpacing: -4.5, color: '#ffffff', lineHeight: 1.02, textShadow: `0 0 90px ${alpha(CYAN, 40)}` }}>
              AGENTS DRIVE <span style={{ color: CYAN }}>THE WEB.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 22, fontSize: 36, color: '#cbd5e1' }}>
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
          transform: `scale(${mix(0.92, 1.02, stageIn)})`,
        }}
      >
        <div style={{ display: 'flex', flexDirection: 'column', gap: 18 }}>
          <div className="font-sans" style={{ fontSize: 54, fontWeight: 800, letterSpacing: -1.8, color: '#ffffff', lineHeight: 1.12 }}>
            Focus never leaves<br />
            <span style={{ color: CYAN }}>your terminal.</span>
          </div>
          <div className="font-sans" style={{ fontSize: 24, color: '#cbd5e1', marginBottom: 12 }}>
            智能体直接操作当前项目浏览器，不抢焦点
          </div>
          {steps.map((s) => {
            const p = pop(frame, fps, s.at, SPRING.snappy);
            return (
              <div
                key={s.cmd}
                className="font-mono"
                style={{
                  padding: '18px 22px',
                  borderRadius: 16,
                  backgroundColor: DARK_CARD,
                  border: `1.5px solid ${alpha(CYAN, 48 * p)}`,
                  boxShadow: `inset 0 1px 0 rgba(255,255,255,0.16), 0 20px 50px rgba(0,0,0,0.45)`,
                  fontSize: 20,
                  color: '#e2e8f0',
                  opacity: Math.min(1, p * 1.6),
                  transform: `translateX(${(1 - p) * -42}px)`,
                }}
              >
                <span style={{ color: CYAN, fontWeight: 700 }}>zshell </span>
                {s.cmd}
              </div>
            );
          })}
        </div>

        <div
          style={{
            height: 760,
            borderRadius: 28,
            backgroundColor: '#ffffff',
            boxShadow: `0 50px 140px rgba(0,0,0,0.75), 0 0 110px ${alpha(CYAN, 30)}`,
            overflow: 'hidden',
            position: 'relative',
            transform: `rotateY(${mix(-10, -4, drift)}deg) rotateX(${mix(5, 2, drift)}deg)`,
            display: 'flex',
            flexDirection: 'column',
          }}
        >
          <SpecularSweep progress={ramp(frame, [90, 320])} opacity={0.28} />
          <div style={{ padding: '18px 24px', backgroundColor: '#f1f5f9', borderBottom: '1px solid #e2e8f0', display: 'flex', alignItems: 'center', gap: 14 }}>
            <div style={{ display: 'flex', gap: 8 }}>
              {['#ff5f57', '#febc2e', '#28c840'].map((c) => <span key={c} style={{ width: 12, height: 12, borderRadius: 999, backgroundColor: c }} />)}
            </div>
            <div className="font-mono" style={{ flex: 1, padding: '10px 18px', borderRadius: 12, backgroundColor: '#ffffff', fontSize: 20, color: '#0f172a', display: 'flex', alignItems: 'center', gap: 10 }}>
              <GlobeIcon size={20} color={BLUE} /> http://localhost:3000
            </div>
            <span className="font-mono" style={{ fontSize: 15, fontWeight: 700, color: '#059669', backgroundColor: '#d1fae5', padding: '6px 12px', borderRadius: 999 }}>
              EasyList ON
            </span>
          </div>

          <div className="font-sans" style={{ padding: 44, flex: 1 }}>
            <div style={{ fontSize: 54, fontWeight: 850, letterSpacing: -2, color: '#0f172a' }}>
              {clicked ? 'Workspace ready.' : 'Atlas.'}
            </div>
            <div
              style={{
                marginTop: 28,
                padding: '20px 26px',
                borderRadius: 16,
                border: `2.5px solid ${query ? BLUE : '#cbd5e1'}`,
                backgroundColor: query ? '#eff6ff' : '#ffffff',
                display: 'flex',
                alignItems: 'center',
                gap: 16,
                fontSize: 30,
              }}
            >
              <SearchIcon size={28} color={query ? BLUE : '#94a3b8'} />
              <span style={{ color: query ? '#0f172a' : '#94a3b8', fontWeight: 600 }}>{query || 'Find a project'}</span>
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
                    backgroundColor: '#f8fafc',
                    border: `1.5px solid ${clicked ? alpha(BLUE, 35) : '#e2e8f0'}`,
                  }}
                >
                  <div style={{ width: 52, height: 7, borderRadius: 99, backgroundColor: i ? VIOLET : CYAN, marginBottom: 16 }} />
                  <div style={{ fontSize: 26, fontWeight: 750, color: '#0f172a' }}>{name}</div>
                  <div style={{ fontSize: 18, color: '#64748b', marginTop: 6 }}>{clicked ? 'Matched via +browser' : 'Active project'}</div>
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
                border: `3.5px solid ${CYAN}`,
                boxShadow: `inset 0 0 60px ${alpha(CYAN, 26)}`,
                opacity: captured,
                pointerEvents: 'none',
              }}
            >
              <div className="font-mono" style={{ position: 'absolute', right: 22, bottom: 22, padding: '12px 22px', borderRadius: 14, backgroundColor: DARK, color: CYAN, fontSize: 22, fontWeight: 800 }}>
                ✓ 1920×1080 CAPTURED
              </div>
            </div>
          ) : null}
        </div>
      </AbsoluteFill>

      {shutter > 0.01 ? (
        <AbsoluteFill style={{ backgroundColor: '#ffffff', opacity: shutter * 0.72, pointerEvents: 'none', zIndex: 20 }} />
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 7 (2070–2400f / 5.5s): "YOU DECIDE." — crisp white/dark stomp + single tactile glass approval pill.
export const BeatAiDecide = ({ frame, fps }: BeatProps) => {
  const stomp = [
    { from: 0, to: 22, text: 'AGENTS', dark: false, fg: DARK },
    { from: 22, to: 44, text: 'RUN', dark: false, fg: DARK },
    { from: 44, to: 72, text: 'PARALLEL.', dark: true, fg: AMBER },
    { from: 72, to: 122, text: 'YOU DECIDE.', dark: false, fg: DARK },
  ] as const;

  const active = stomp.find((w) => frame >= w.from && frame < w.to);
  if (active) {
    const local = frame - active.from;
    const slam = pop(local, fps, 0, { damping: 18, mass: 0.65, stiffness: 280 });
    return (
      <AbsoluteFill style={{ backgroundColor: active.dark ? DARK : '#ffffff', alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        {active.dark ? (
          <>
            <AuroraField frame={frame * 2} fps={fps} palette={[AMBER, PINK, VIOLET]} intensity={1.3} showGrid={false} />
            <AnamorphicFlare color={AMBER} top="50%" opacity={0.85} width={1700} />
          </>
        ) : null}
        <div
          className="font-sans"
          style={{
            position: 'relative',
            fontSize: active.text.length > 8 ? 176 : 210,
            fontWeight: 900,
            letterSpacing: -6,
            color: active.fg,
            transform: `scale(${mix(1.18, 1, slam)})`,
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
    <AbsoluteFill
      style={{
        backgroundColor: '#f8fafc',
        backgroundImage: 'radial-gradient(ellipse 75% 60% at 50% 0%, rgba(79,139,255,0.14), transparent 65%), radial-gradient(ellipse 60% 50% at 85% 95%, rgba(52,211,153,0.14), transparent 60%)',
        alignItems: 'center',
        justifyContent: 'center',
      }}
    >
      <div style={{ width: 1380, transform: `scale(${mix(0.92, 1, enter)})` }}>
        <div
          style={{
            padding: '54px 62px',
            borderRadius: 34,
            backgroundColor: '#ffffff',
            border: '1.5px solid rgba(15,23,42,0.1)',
            boxShadow: '0 46px 130px rgba(15,23,42,0.15)',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            gap: 36,
            position: 'relative',
            overflow: 'hidden',
          }}
        >
          <SpecularSweep progress={ramp(local, [10, 190])} opacity={0.32} />
          <div>
            <div className="font-mono" style={{ fontSize: 22, fontWeight: 700, color: approved > 0.5 ? '#059669' : '#d97706' }}>
              CLAUDE CODE · ⌘⌥A AGENT PALETTE
            </div>
            <div className="font-sans" style={{ marginTop: 12, fontSize: 48, fontWeight: 800, letterSpacing: -1.5, color: '#0f172a' }}>
              Allow edit to <span className="font-mono">src/routes.ts</span>?
            </div>
            <div className="font-sans" style={{ marginTop: 10, fontSize: 24, color: '#64748b' }}>
              人工把关权限审批 · 上下文草稿永不自动提交
            </div>
          </div>

          {approved > 0.5 ? (
            <div
              className="font-sans"
              style={{
                padding: '24px 40px',
                borderRadius: 22,
                backgroundColor: '#059669',
                color: '#ffffff',
                fontSize: 32,
                fontWeight: 800,
                whiteSpace: 'nowrap',
                transform: `scale(${0.86 + approved * 0.14})`,
                boxShadow: '0 20px 55px rgba(5,150,105,0.4)',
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
                  boxShadow: `0 20px 55px ${alpha(BLUE, 45 + press * 30)}`,
                }}
              >
                Allow
              </div>
              <div className="font-sans" style={{ padding: '24px 36px', borderRadius: 22, backgroundColor: '#f1f5f9', color: '#0f172a', fontSize: 32, fontWeight: 700 }}>
                Deny
              </div>
            </div>
          )}
        </div>

        <div
          className="font-mono"
          style={{
            marginTop: 28,
            padding: '24px 38px',
            borderRadius: 22,
            backgroundColor: '#0c1220',
            color: '#e2e8f0',
            display: 'flex',
            alignItems: 'center',
            gap: 24,
            fontSize: 25,
            boxShadow: '0 24px 70px rgba(15,23,42,0.22)',
            opacity: queueIn,
            transform: `translateY(${(1 - queueIn) * 28}px)`,
          }}
        >
          <span style={{ color: CYAN, fontWeight: 800 }}>PROMPT QUEUE · ⌘⇧M</span>
          <span style={{ color: '#64748b' }}>|</span>
          <span>pnpm test</span>
          <span style={{ color: GREEN, fontWeight: 700, marginLeft: 'auto' }}>→ Dispatched at idle zsh prompt</span>
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 8 (2400–2730f / 5.5s): "FORK" — volumetric ultraviolet aurora + glowing SVG beam split.
export const BeatFork = ({ frame, fps }: BeatProps) => {
  const beam = ramp(frame, [0, 74]);
  const split = pop(frame, fps, 72, SPRING.camera);
  const report = ramp(frame, [130, 270], [0.15, 1]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <AuroraField frame={frame + 2100} fps={fps} palette={[VIOLET, PINK, CYAN]} intensity={1.35} baseColor="#070514" />
      <AnamorphicFlare color={VIOLET} top="50%" opacity={0.75} width={1760} />

      <svg width={1920} height={1080} style={{ position: 'absolute', inset: 0 }}>
        <line x1={120} y1={540} x2={120 + 620 * beam} y2={540} stroke={VIOLET} strokeWidth={7} strokeLinecap="round" />
        <path d="M 740 540 C 880 540, 880 320, 1040 320" fill="none" stroke={CYAN} strokeWidth={6} strokeDasharray={520} strokeDashoffset={520 * (1 - split)} />
        <path d="M 740 540 C 880 540, 880 760, 1040 760" fill="none" stroke={PINK} strokeWidth={6} strokeDasharray={520} strokeDashoffset={520 * (1 - split)} />
      </svg>

      <div style={{ position: 'absolute', left: 110, top: 270 }}>
        <div className="font-sans" style={{ fontSize: 120, fontWeight: 900, letterSpacing: -4, color: '#ffffff', lineHeight: 1, textShadow: `0 0 80px ${alpha(VIOLET, 45)}` }}>
          FORK<br />
          <span style={{ color: VIOLET }}>LIVE.</span>
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 28, color: '#cbd5e1' }}>
          原生会话分叉 · 不改写原线程
        </div>
      </div>

      <div
        style={{
          position: 'absolute',
          left: 696,
          top: 496,
          width: 88,
          height: 88,
          borderRadius: 999,
          backgroundColor: VIOLET,
          boxShadow: `0 0 80px 12px ${alpha(VIOLET, 85)}`,
          display: 'grid',
          placeItems: 'center',
          transform: `scale(${0.6 + split * 0.4})`,
        }}
      >
        <BranchIcon size={42} color={DARK} strokeWidth={2.4} />
      </div>

      <div
        style={{
          position: 'absolute',
          left: 1050,
          top: 180,
          width: 760,
          padding: '34px 38px',
          borderRadius: 26,
          backgroundColor: DARK_CARD,
          border: `1.5px solid ${alpha(CYAN, 52)}`,
          boxShadow: `inset 0 1px 0 rgba(255,255,255,0.2), 0 30px 90px rgba(0,0,0,0.55)`,
          opacity: split,
          transform: `translateX(${(1 - split) * 80}px)`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 18, color: CYAN, fontWeight: 700 }}>ORIGINAL · UNTOUCHED</div>
        <div className="font-sans" style={{ marginTop: 10, fontSize: 34, fontWeight: 750, color: '#ffffff' }}>Review API routes</div>
        <div className="font-mono" style={{ marginTop: 12, fontSize: 20, color: '#94a3b8' }}>Claude Code · ~/src/atlas</div>
      </div>

      <div
        style={{
          position: 'absolute',
          left: 1050,
          top: 580,
          width: 760,
          padding: '34px 38px',
          borderRadius: 26,
          backgroundColor: 'rgba(28, 16, 54, 0.9)',
          border: `2px solid ${alpha(PINK, 65)}`,
          boxShadow: `inset 0 1px 0 rgba(255,255,255,0.22), 0 30px 100px ${alpha(VIOLET, 34)}`,
          opacity: split,
          transform: `translateX(${(1 - split) * 80}px)`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 18, color: PINK, fontWeight: 700 }}>FORKED PANE · NEW STRATEGY</div>
        <div className="font-mono" style={{ marginTop: 12, fontSize: 24, color: '#ffffff' }}>› Try streaming error recovery</div>
        <div style={{ marginTop: 22 }}>
          <div className="font-mono" style={{ display: 'flex', justifyContent: 'space-between', fontSize: 18, color: '#cbd5e1', marginBottom: 10 }}>
            <span>zshell +agent report --json</span>
            <span style={{ color: GREEN, fontWeight: 700 }}>{Math.round(report * 100)}%</span>
          </div>
          <div style={{ height: 8, borderRadius: 99, backgroundColor: 'rgba(255,255,255,0.12)', overflow: 'hidden' }}>
            <div style={{ width: `${report * 100}%`, height: '100%', backgroundColor: report > 0.96 ? GREEN : PINK, borderRadius: 99 }} />
          </div>
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 9 (2730–3090f / 6s): Macro Live Editable Diff -> Whip-Pan -> Luminous Emerald APPROVED!
export const BeatDiffApprove = ({ frame, fps }: BeatProps) => {
  const edited = frame >= 64;
  const saved = pop(frame, fps, 118, SPRING.snappy);
  const whip = pop(frame, fps, 168, SPRING.camera);
  const approved = pop(frame, fps, 232, SPRING.bouncy);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <AuroraField frame={frame + 2400} fps={fps} palette={[BLUE, CYAN, GREEN]} intensity={1.25} />

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${-whip * 1920}px)` }}>
        <div style={{ width: 1700 }}>
          <div className="font-mono" style={{ fontSize: 22, color: CYAN, marginBottom: 20, letterSpacing: 2 }}>
            LIVE EDITABLE DIFF · SRC/SESSION.TS
          </div>
          <div
            className="font-mono"
            style={{
              borderRadius: 28,
              overflow: 'hidden',
              backgroundColor: DARK_CARD,
              border: '1.5px solid rgba(255,255,255,0.18)',
              boxShadow: `inset 0 1px 0 rgba(255,255,255,0.18), 0 40px 120px rgba(0,0,0,0.65)`,
              fontSize: 38,
              lineHeight: 2.0,
              position: 'relative',
            }}
          >
            <SpecularSweep progress={ramp(frame, [0, 160])} opacity={0.14} />
            <div style={{ padding: '12px 42px', color: '#94a3b8' }}>42  function reconnect() {'{'}</div>
            <div style={{ padding: '12px 42px', backgroundColor: alpha(RED, 18), color: RED, textDecoration: edited ? 'line-through' : 'none', opacity: edited ? 0.45 : 1 }}>
              43 -  resetScrollback();
            </div>
            <div style={{ padding: '14px 42px', backgroundColor: alpha(GREEN, 20), color: GREEN, fontWeight: 700 }}>
              43 +  {edited ? 'restoreScrollback({ keepHistory: true });' : 'restoreScrollback();'}
              <span style={{ display: 'inline-block', width: 5, height: 40, marginLeft: 6, verticalAlign: 'text-bottom', backgroundColor: GREEN, opacity: cursorOpacity(frame, false) }} />
            </div>
            <div style={{ padding: '12px 42px', color: '#94a3b8' }}>44  attachTerminal();</div>
          </div>

          <div style={{ marginTop: 34, display: 'flex', alignItems: 'center', gap: 22 }}>
            <span className="font-mono" style={{ padding: '12px 24px', borderRadius: 14, backgroundColor: BLUE, color: '#ffffff', fontSize: 26, fontWeight: 800, boxShadow: `0 0 36px ${alpha(BLUE, 55)}` }}>⌘S</span>
            <span className="font-sans" style={{ fontSize: 36, fontWeight: 700, color: '#ffffff', opacity: saved }}>
              Saved directly to working tree.
            </span>
          </div>
        </div>
      </AbsoluteFill>

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${(1 - whip) * 1920}px)` }}>
        <AuroraField frame={frame + 2600} fps={fps} palette={[GREEN, CYAN, '#10b981']} intensity={1.4} baseColor="#031610" />
        <AnamorphicFlare color={GREEN} top="50%" opacity={0.9} width={1820} />
        <div style={{ position: 'relative', textAlign: 'center', maxWidth: 1400 }}>
          <div className="font-mono" style={{ fontSize: 28, color: GREEN, letterSpacing: 2 }}>
            GITHUB PULL REQUEST #128 · FEAT/RECONNECT
          </div>
          <div
            className="font-sans"
            style={{
              marginTop: 26,
              fontSize: 184,
              fontWeight: 900,
              letterSpacing: -6,
              color: '#ffffff',
              lineHeight: 1,
              textShadow: `0 0 90px ${alpha(GREEN, 50)}`,
              transform: `scale(${mix(1.25, 1, approved)})`,
            }}
          >
            APPROVED<span style={{ color: GREEN }}>.</span>
          </div>
          <div className="font-sans" style={{ marginTop: 28, fontSize: 34, color: '#a7f3d0' }}>
            在 Diff 旁直接回复讨论、提交审查 · 安全删除分支自动备份
          </div>
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

// Beat 10 (3090–3330f / 4s): "NEVER LOST." — 3 rapid 1.33s luminous beats.
export const BeatNeverLost = ({ frame, fps }: BeatProps) => {
  if (frame < 80) {
    const slam = pop(frame, fps, 0, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <AuroraField frame={frame + 2800} fps={fps} palette={[CYAN, GREEN, BLUE]} intensity={1.35} />
        <AnamorphicFlare color={CYAN} top="50%" opacity={0.85} width={1750} />
        <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(1.12, 1, slam)})` }}>
          <div className="font-sans" style={{ fontSize: 130, fontWeight: 900, letterSpacing: -4, color: '#ffffff', lineHeight: 1.04, textShadow: `0 0 80px ${alpha(CYAN, 38)}` }}>
            QUIT. REOPEN.<br />
            <span style={{ color: CYAN }}>STILL ALIVE.</span>
          </div>
          <div className="font-mono" style={{ marginTop: 32, fontSize: 32, color: GREEN }}>
            ● PID 3421 RECONNECTED · ZERO INTERRUPTED BUILDS
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  if (frame < 160) {
    const local = frame - 80;
    const progress = ramp(local, [0, 44]);
    const toast = pop(local, fps, 42, SPRING.bouncy);
    return (
      <AbsoluteFill
        style={{
          backgroundColor: '#ffffff',
          backgroundImage: 'radial-gradient(ellipse 80% 50% at 50% 0%, rgba(52,211,153,0.16), transparent 65%)',
          alignItems: 'center',
          justifyContent: 'center',
        }}
      >
        <div style={{ position: 'absolute', left: 0, right: 0, top: 0, height: 14, backgroundColor: '#e2e8f0' }}>
          <div style={{ width: `${progress * 100}%`, height: '100%', backgroundColor: progress > 0.96 ? '#059669' : BLUE }} />
        </div>
        <div style={{ textAlign: 'center' }}>
          <div className="font-sans" style={{ fontSize: 150, fontWeight: 900, letterSpacing: -5, color: DARK }}>
            DONE<span style={{ color: '#059669' }}>.</span>
          </div>
          <div
            style={{
              marginTop: 30,
              display: 'inline-flex',
              alignItems: 'center',
              gap: 18,
              padding: '22px 38px',
              borderRadius: 24,
              backgroundColor: DARK,
              color: '#ffffff',
              boxShadow: '0 30px 80px rgba(15,23,42,0.22)',
              opacity: toast,
              transform: `translateY(${(1 - toast) * 28}px)`,
            }}
          >
            <BellIcon size={32} color={GREEN} />
            <span className="font-sans" style={{ fontSize: 28, fontWeight: 700 }}>bun run build finished · 32s · Exit 0</span>
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  const local = frame - 160;
  const flip = pop(local, fps, 24, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      {flip > 0.5 ? (
        <>
          <AuroraField frame={frame + 3000} fps={fps} palette={[VIOLET, BLUE, PINK]} intensity={1.4} baseColor="#0d0924" />
          <AnamorphicFlare color={VIOLET} top="50%" opacity={0.8} width={1700} />
        </>
      ) : (
        <AbsoluteFill style={{ backgroundColor: '#f1f5f9' }} />
      )}
      <div style={{ position: 'relative', textAlign: 'center' }}>
        <div className="font-mono" style={{ fontSize: 26, color: flip > 0.5 ? VIOLET : BLUE, letterSpacing: 2 }}>
          MATCH: */SRC/ATLAS* · ZSH
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 122, fontWeight: 900, letterSpacing: -4, color: flip > 0.5 ? '#ffffff' : DARK }}>
          AUTO PROFILES.
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: flip > 0.5 ? '#c4b5fd' : '#475569' }}>
          按目录与程序自动切换主题、光标与环境变量
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 11 (3330–3600f / 4.5s): Kaleidoscope Color-World Finale -> seamless dark studio handoff into BentoGrid.
export const BeatKaleidoscope = ({ frame, fps }: BeatProps) => {
  const worlds = [
    { name: 'Catppuccin Latte', bg: '#eff1f5', fg: '#4c4f69', accent: '#8839ef', dark: false, cursor: 'bar' as const },
    { name: 'PaperColor Light', bg: '#fffef8', fg: '#262626', accent: '#0087af', dark: false, cursor: 'block' as const },
    { name: 'Cobalt Midnight', bg: '#071126', fg: '#f8fafc', accent: '#38bdf8', dark: true, cursor: 'underline' as const },
    { name: 'Catppuccin Mocha', bg: '#0d0b1a', fg: '#cdd6f4', accent: '#cba6f7', dark: true, cursor: 'bar' as const },
  ];

  const index = Math.min(worlds.length - 1, Math.floor(frame / 62));
  const world = worlds[index];
  const local = frame - index * 62;
  const popIn = pop(local, fps, 0, { damping: 20, mass: 0.7, stiffness: 260 });
  const fadeToBento = ramp(frame, [242, 270], [1, 0]);

  return (
    <AbsoluteFill style={{ backgroundColor: world.bg, alignItems: 'center', justifyContent: 'center', overflow: 'hidden', opacity: fadeToBento }}>
      {world.dark ? (
        <>
          <AuroraField frame={frame + 3300} fps={fps} palette={[world.accent, BLUE, PINK]} intensity={1.35} baseColor={world.bg} />
          <AnamorphicFlare color={world.accent} top="50%" opacity={0.8} width={1750} />
        </>
      ) : null}
      <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(0.94, 1.02, popIn)})` }}>
        <div className="font-mono" style={{ fontSize: 26, fontWeight: 700, letterSpacing: 3, color: world.accent }}>
          {world.name.toUpperCase()} · JETBRAINS MONO + PINGFANG SC
        </div>
        <div
          className="font-mono"
          style={{
            marginTop: 28,
            fontSize: 82,
            fontWeight: 700,
            letterSpacing: -2,
            color: world.fg,
            fontVariantLigatures: 'normal',
            fontFeatureSettings: '"liga" 1, "calt" 1, "zero" 1',
            textShadow: world.dark ? `0 0 60px ${alpha(world.accent, 35)}` : undefined,
          }}
        >
          ready !== null =&gt; ship()
          <span
            style={{
              display: 'inline-block',
              marginLeft: 10,
              verticalAlign: 'text-bottom',
              width: world.cursor === 'bar' ? 8 : 44,
              height: world.cursor === 'underline' ? 8 : 82,
              backgroundColor: world.accent,
            }}
          />
        </div>
        <div className="font-sans" style={{ marginTop: 28, fontSize: 40, fontWeight: 700, color: world.fg, opacity: 0.85 }}>
          实时主题 · 参数化快捷命令 · 17 种语言 · 原生 macOS 权限助手
        </div>
      </div>
    </AbsoluteFill>
  );
};
