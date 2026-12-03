import { AbsoluteFill } from 'remotion';
import { GlassCard, SilkCanvas } from '../../components/GlassSurface';
import { BellIcon, BranchIcon, CheckIcon, GlobeIcon, SearchIcon } from '../../components/Icons';
import { AnimatedBeam, BorderBeam, LightSweep, OverlapTransition, OversizedCursor } from '../../components/MotionPrimitives';
import { during, linear, mix, pop, ramp, SPRING, zoomSeamIn } from '../../lib/motion';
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

// Beat 6 (1590–2070f / 8s): HERO BREATHE MOMENT — "+browser" telekinesis with causal OversizedCursor,
// step checkmarks, active CLI BorderBeam, and crisp viewfinder screenshot capture (zero screen whiteout).
export const BeatBrowserHero = ({ frame, fps }: BeatProps) => {
  const headlineOut = ramp(frame, [58, 80], [1, 0]);
  const stageIn = pop(frame, fps, 64, SPRING.camera);
  const drift = ramp(frame, [68, 480]);

  const query = 'terminal'.slice(0, typedLength('terminal', frame, 168, 224));
  const clicked = frame >= 252;
  const clickPress = during(frame, 250, 266, 4);
  const capturePulse = during(frame, 326, 350, 6);
  const captured = pop(frame, fps, 332, SPRING.snappy);

  const steps = [
    { at: 96, doneAt: 152, cmd: '+browser navigate http://localhost:3000 --wait' },
    { at: 158, doneAt: 234, cmd: "+browser fill --selector '#search' --text 'terminal'" },
    { at: 242, doneAt: 296, cmd: "+browser click --selector '#submit'" },
    { at: 312, doneAt: 344, cmd: '+browser screenshot --output /tmp/page.png' },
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
          padding: '84px 86px 92px',
          display: 'grid',
          gridTemplateColumns: '0.92fr 1.08fr',
          gap: 36,
          alignItems: 'center',
          opacity: ramp(frame, [66, 92]),
          transform: `scale(${mix(0.94, 1.0, stageIn)})`,
        }}
      >
        <div style={{ display: 'flex', flexDirection: 'column', gap: 15 }}>
          <div className="font-sans" style={{ fontSize: 54, fontWeight: 850, letterSpacing: -1.8, color: INK, lineHeight: 1.12 }}>
            Focus never leaves<br />
            <span style={{ color: BLUE }}>your terminal.</span>
          </div>
          <div className="font-sans" style={{ fontSize: 24, color: MUTED, marginBottom: 8 }}>
            智能体直接操作当前项目浏览器，不抢焦点
          </div>
          {steps.map((s, idx) => {
            const p = pop(frame, fps, s.at, SPRING.snappy);
            const isDone = frame >= s.doneAt;
            const isActive = frame >= s.at && !isDone;
            return (
              <GlassCard
                key={s.cmd}
                radius={18}
                style={{
                  padding: '18px 22px',
                  display: 'flex',
                  alignItems: 'center',
                  gap: 14,
                  opacity: Math.min(1, p * 1.6),
                  transform: `translateX(${(1 - p) * -36}px)`,
                }}
              >
                <BorderBeam
                  id={`browser-step-${idx}`}
                  frame={frame}
                  radius={18}
                  colorFrom={BLUE}
                  colorTo={TEAL}
                  duration={100}
                  opacity={isActive ? 0.85 : 0}
                />
                <span
                  style={{
                    width: 24,
                    height: 24,
                    borderRadius: 999,
                    flexShrink: 0,
                    display: 'grid',
                    placeItems: 'center',
                    backgroundColor: isDone ? alpha(GREEN, 14) : alpha(BLUE, 12),
                    color: isDone ? GREEN : BLUE,
                    fontSize: 13,
                    fontWeight: 700,
                  }}
                >
                  {isDone ? <CheckIcon size={14} color={GREEN} strokeWidth={2.6} /> : idx + 1}
                </span>
                <div className="font-mono" style={{ fontSize: 19.5, color: INK }}>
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
            transform: `rotateY(${mix(-8, -2.5, drift)}deg) rotateX(${mix(4.5, 1.5, drift)}deg)`,
            display: 'flex',
            flexDirection: 'column',
          }}
        >
          <div style={{ padding: '18px 24px', backgroundColor: 'rgba(241, 245, 251, 0.72)', borderBottom: '1px solid rgba(15,23,42,0.08)', display: 'flex', alignItems: 'center', gap: 14 }}>
            <div style={{ display: 'flex', gap: 8 }}>
              {['#ff5f57', '#febc2e', '#28c840'].map((c) => <span key={c} style={{ width: 12, height: 12, borderRadius: 999, backgroundColor: c }} />)}
            </div>
            <div className="font-mono" style={{ flex: 1, padding: '10px 18px', borderRadius: 12, backgroundColor: 'rgba(255,255,255,0.92)', border: '1px solid rgba(15,23,42,0.08)', fontSize: 20, color: INK, display: 'flex', alignItems: 'center', gap: 10 }}>
              <GlobeIcon size={20} color={BLUE} /> http://localhost:3000
            </div>
            <span className="font-mono" style={{ fontSize: 15, fontWeight: 700, color: GREEN, backgroundColor: alpha(GREEN, 12), padding: '6px 12px', borderRadius: 999 }}>
              EasyList ON
            </span>
          </div>

          <div className="font-sans" style={{ padding: 44, flex: 1, position: 'relative' }}>
            <div style={{ fontSize: 54, fontWeight: 850, letterSpacing: -2, color: INK }}>
              {clicked ? 'Workspace ready.' : 'Atlas.'}
            </div>
            <div
              style={{
                marginTop: 28,
                padding: '20px 26px',
                borderRadius: 16,
                border: `2px solid ${query ? BLUE : 'rgba(15,23,42,0.12)'}`,
                backgroundColor: query ? 'rgba(0, 113, 227, 0.05)' : 'rgba(255,255,255,0.9)',
                display: 'flex',
                alignItems: 'center',
                gap: 16,
                fontSize: 30,
              }}
            >
              <SearchIcon size={28} color={query ? BLUE : '#94a3b8'} />
              <span style={{ color: query ? INK : '#94a3b8', fontWeight: 600 }}>{query || 'Find a project'}</span>
              <span
                style={{
                  marginLeft: 'auto',
                  padding: '8px 22px',
                  borderRadius: 12,
                  backgroundColor: BLUE,
                  color: '#ffffff',
                  fontSize: 22,
                  fontWeight: 700,
                  transform: `scale(${1 - clickPress * 0.08})`,
                }}
              >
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
                    backgroundColor: 'rgba(255,255,255,0.86)',
                    border: `1.5px solid ${clicked ? alpha(BLUE, 34) : 'rgba(15,23,42,0.08)'}`,
                  }}
                >
                  <div style={{ width: 52, height: 6, borderRadius: 99, backgroundColor: i ? VIOLET : TEAL, marginBottom: 16 }} />
                  <div style={{ fontSize: 26, fontWeight: 750, color: INK }}>{name}</div>
                  <div style={{ fontSize: 18, color: MUTED, marginTop: 6 }}>{clicked ? 'Matched via +browser' : 'Active project'}</div>
                </div>
              ))}
            </div>

            <OversizedCursor
              frame={frame}
              size={58}
              waypoints={[
                { at: 146, x: 460, y: 780 },
                { at: 166, x: 260, y: 205, ease: 'out' },
                { at: 228, x: 260, y: 205 },
                { at: 248, x: 776, y: 198, ease: 'out' },
                { at: 280, x: 776, y: 198 },
                { at: 316, x: 960, y: 780, ease: 'in' },
              ]}
              clicks={[166, 252]}
            />
          </div>

          {/* Crisp macOS viewfinder capture frame confined inside the browser card (zero white screen flash) */}
          {captured > 0.02 ? (
            <div
              style={{
                position: 'absolute',
                inset: 18,
                borderRadius: 20,
                border: `2.5px solid ${BLUE}`,
                backgroundColor: alpha(BLUE, 9 * capturePulse),
                boxShadow: `inset 0 0 ${32 * capturePulse}px ${alpha(BLUE, 28 * capturePulse)}`,
                opacity: captured,
                transform: `scale(${1 + capturePulse * 0.014})`,
                pointerEvents: 'none',
              }}
            >
              <div className="font-mono" style={{ position: 'absolute', right: 22, bottom: 22, padding: '12px 22px', borderRadius: 14, backgroundColor: INK, color: '#ffffff', fontSize: 21, fontWeight: 700, boxShadow: '0 14px 36px rgba(15,23,42,0.28)' }}>
                ✓ /tmp/page.png · 1920×1080
              </div>
            </div>
          ) : null}
        </GlassCard>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

// Beat 7 (2070–2400f / 5.5s): "YOU DECIDE." — smooth overlapping kinetic phrases
// dissolving directly into the 3-tier macOS Approval Workspace (zero dark-pill strobe or hard cut).
export const BeatAiDecide = ({ frame, fps }: BeatProps) => {
  const stomp = [
    { from: 0, to: 26, text: 'AGENTS', badge: false, fg: INK },
    { from: 20, to: 48, text: 'RUN', badge: false, fg: INK },
    { from: 42, to: 76, text: 'PARALLEL.', badge: true, fg: VIOLET },
    { from: 68, to: 124, text: 'YOU DECIDE.', badge: false, fg: BLUE },
  ] as const;

  const stageStart = 112;
  const local = Math.max(0, frame - stageStart);
  const stageReveal = ramp(frame, [stageStart, stageStart + 16]);
  const enter = pop(local, fps, 0, SPRING.snappy);
  const clickAt = 90;
  const press = during(local, clickAt - 4, clickAt + 12, 4);
  const approved = pop(local, fps, clickAt, SPRING.bouncy);
  const queueIn = pop(local, fps, 114, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />

      {stomp.map((w, idx) => {
        if (frame < w.from || frame >= w.to) return null;
        const enterIn = idx === 0 ? 1 : ramp(frame, [w.from, w.from + 7]);
        const exitOut = ramp(frame, [w.to - 10, w.to], [1, 0]);
        const opacity = Math.min(enterIn, exitOut);
        const y = (idx === 0 ? 0 : (1 - enterIn) * 20) + (1 - exitOut) * -28;
        const scale = mix(1.06, 1, enterIn) * mix(0.96, 1, exitOut);
        return (
          <div
            key={w.text}
            className="font-sans"
            style={{
              position: 'absolute',
              fontSize: w.text.length > 8 ? 168 : 202,
              fontWeight: 900,
              letterSpacing: -6,
              lineHeight: 1.05,
              color: w.fg,
              backgroundColor: w.badge ? alpha(VIOLET, 10) : 'transparent',
              border: w.badge ? `2px solid ${alpha(VIOLET, 28)}` : undefined,
              padding: w.badge ? '14px 58px' : 0,
              borderRadius: w.badge ? 40 : 0,
              boxShadow: w.badge ? '0 24px 64px rgba(109, 40, 217, 0.12)' : undefined,
              opacity,
              transform: `translateY(${y}px) scale(${scale})`,
            }}
          >
            {w.text}
          </div>
        );
      })}

      {frame >= stageStart ? (
        <>
          <div
            style={{
              position: 'relative',
              width: 1460,
              display: 'flex',
              flexDirection: 'column',
              gap: 22,
              opacity: stageReveal,
              transform: `scale(${mix(0.95, 1, enter)})`,
            }}
          >
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3, 1fr)', gap: 18 }}>
              {[
                { name: 'codex · tests', status: 'Working', tone: AMBER },
                { name: 'claude · routes', status: approved > 0.5 ? 'Working' : 'Blocked · Approval', tone: approved > 0.5 ? GREEN : RED },
                { name: 'gemini · docs', status: 'Done', tone: GREEN },
              ].map((agent) => (
                <GlassCard key={agent.name} radius={20} style={{ padding: '18px 24px', display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
                  <span className="font-mono" style={{ fontSize: 20, fontWeight: 650, color: INK }}>{agent.name}</span>
                  <span className="font-mono" style={{ display: 'inline-flex', alignItems: 'center', gap: 8, padding: '5px 12px', borderRadius: 999, fontSize: 15, fontWeight: 700, color: agent.tone, backgroundColor: alpha(agent.tone, 12) }}>
                    <span style={{ width: 7, height: 7, borderRadius: 999, backgroundColor: agent.tone }} />
                    {agent.status}
                  </span>
                </GlassCard>
              ))}
            </div>

            <GlassCard radius={32} style={{ padding: '48px 56px', display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 36 }}>
              <BorderBeam
                id="ai-approve"
                frame={local}
                radius={32}
                colorFrom={approved > 0.5 ? GREEN : BLUE}
                colorTo={approved > 0.5 ? TEAL : AMBER}
                duration={130}
                opacity={0.85}
              />
              <div>
                <div className="font-mono" style={{ fontSize: 21, fontWeight: 700, color: approved > 0.5 ? GREEN : AMBER }}>
                  CLAUDE CODE · ⌘⇧A AGENT ATTENTION
                </div>
                <div className="font-sans" style={{ marginTop: 12, fontSize: 48, fontWeight: 850, letterSpacing: -1.5, color: INK }}>
                  Allow edit to <span className="font-mono">src/routes.ts</span>?
                </div>
                <div className="font-sans" style={{ marginTop: 10, fontSize: 24, color: MUTED }}>
                  人工把关权限审批 · Agent Context Draft 永不自动提交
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
                  <div className="font-sans" style={{ padding: '24px 36px', borderRadius: 22, backgroundColor: 'rgba(15,23,42,0.07)', color: INK, fontSize: 32, fontWeight: 700 }}>
                    Deny
                  </div>
                </div>
              )}
            </GlassCard>

            <GlassCard
              dark
              radius={22}
              style={{
                padding: '24px 36px',
                display: 'flex',
                alignItems: 'center',
                gap: 22,
                opacity: queueIn,
                transform: `translateY(${(1 - queueIn) * 20}px)`,
              }}
            >
              <span className="font-mono" style={{ fontSize: 22, color: '#38bdf8', fontWeight: 800 }}>PROMPT QUEUE · ⌘⇧M</span>
              <span style={{ color: '#475569' }}>|</span>
              <span className="font-mono" style={{ fontSize: 22, color: '#ffffff' }}>pnpm test</span>
              <span className="font-mono" style={{ fontSize: 20, color: '#34d399', fontWeight: 700, marginLeft: 'auto' }}>→ Dispatched at idle zsh prompt</span>
            </GlassCard>
          </div>

          <OversizedCursor
            frame={local}
            size={72}
            rippleColor={GREEN}
            waypoints={[
              { at: 42, x: 1310, y: 1150 },
              { at: 80, x: 1360, y: 540, ease: 'out' },
              { at: 108, x: 1360, y: 540 },
              { at: 156, x: 1740, y: 820, ease: 'out' },
            ]}
            clicks={[clickAt]}
          />
        </>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 8 (2400–2730f / 5.5s): "FORK" — Magic UI AnimatedBeam split + structured agent child-task progress.
export const BeatFork = ({ frame, fps }: BeatProps) => {
  const trunk = ramp(frame, [0, 68]);
  const split = pop(frame, fps, 68, SPRING.camera);
  const pulse = linear(frame, [74, 290]);
  const report = ramp(frame, [120, 265], [0.15, 1]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <SilkCanvas tone="lilac" />

      <svg width={1920} height={1080} style={{ position: 'absolute', inset: 0 }}>
        <AnimatedBeam
          id="fork-trunk"
          d="M 110 540 L 740 540"
          progress={trunk}
          baseColor={alpha(VIOLET, 35)}
          pulseColor={VIOLET}
          strokeWidth={4.5}
          pulseLength={260}
        />
        <AnimatedBeam
          id="fork-top"
          d="M 740 540 C 880 540, 880 320, 1045 320"
          progress={Math.min(1, split * 0.7 + pulse * 0.6)}
          baseColor={alpha(BLUE, 38)}
          pulseColor={BLUE}
          strokeWidth={4.5}
          pulseLength={240}
        />
        <AnimatedBeam
          id="fork-bot"
          d="M 740 540 C 880 540, 880 740, 1045 740"
          progress={Math.min(1, split * 0.7 + pulse * 0.6)}
          baseColor={alpha(VIOLET, 38)}
          pulseColor={VIOLET}
          strokeWidth={4.5}
          pulseLength={240}
        />
      </svg>

      <div style={{ position: 'absolute', left: 110, top: 176 }}>
        <div className="font-sans" style={{ fontSize: 120, fontWeight: 900, letterSpacing: -4, color: INK, lineHeight: 1 }}>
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
          boxShadow: `0 0 ${48 * split}px ${alpha(VIOLET, 35)}, 0 20px 50px rgba(15,23,42,0.12)`,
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
          top: 170,
          width: 760,
          padding: '34px 38px',
          opacity: split,
          transform: `translateX(${(1 - split) * 70}px)`,
        }}
      >
        <div className="font-mono" style={{ fontSize: 18, color: BLUE, fontWeight: 700 }}>ORIGINAL · UNTOUCHED</div>
        <div className="font-sans" style={{ marginTop: 10, fontSize: 34, fontWeight: 750, color: INK }}>Review API routes</div>
        <div className="font-mono" style={{ marginTop: 12, fontSize: 20, color: MUTED }}>Claude Code · ~/src/atlas · History preserved</div>
      </GlassCard>

      <GlassCard
        radius={26}
        style={{
          position: 'absolute',
          left: 1050,
          top: 540,
          width: 760,
          padding: '34px 38px',
          opacity: split,
          transform: `translateX(${(1 - split) * 70}px)`,
        }}
      >
        <BorderBeam id="fork-new" frame={frame} radius={26} colorFrom={VIOLET} colorTo={GREEN} duration={150} opacity={split * 0.78} />
        <div className="font-mono" style={{ fontSize: 18, color: VIOLET, fontWeight: 700 }}>FORKED PANE · NEW STRATEGY</div>
        <div className="font-mono" style={{ marginTop: 10, fontSize: 24, color: INK }}>› Try streaming error recovery</div>
        <div style={{ marginTop: 22 }}>
          <div className="font-mono" style={{ display: 'flex', justifyContent: 'space-between', fontSize: 18, color: MUTED, marginBottom: 10 }}>
            <span>zshell +agent report --json</span>
            <span style={{ color: GREEN, fontWeight: 700 }}>{Math.round(report * 100)}%</span>
          </div>
          <div style={{ height: 8, borderRadius: 99, backgroundColor: 'rgba(15,23,42,0.08)', overflow: 'hidden' }}>
            <div style={{ width: `${report * 100}%`, height: '100%', backgroundColor: report > 0.96 ? GREEN : VIOLET, borderRadius: 99 }} />
          </div>
          <div className="font-mono" style={{ marginTop: 14, display: 'flex', gap: 16, fontSize: 15.5, color: MUTED }}>
            <span style={{ color: GREEN, fontWeight: 700 }}>✓ compile 100%</span>
            <span style={{ color: report > 0.96 ? GREEN : VIOLET, fontWeight: 600 }}>
              {report > 0.96 ? '✓ tests 100%' : `● tests ${Math.round(report * 100)}%`}
            </span>
          </div>
        </div>
      </GlassCard>
    </AbsoluteFill>
  );
};

// Beat 9 (2730–3090f / 6s): Live Editable Diff -> Whip-Pan -> Inverse Zoom APPROVED. + GitHub PR Checks.
export const BeatDiffApprove = ({ frame, fps }: BeatProps) => {
  const edited = frame >= 60;
  const saved = pop(frame, fps, 114, SPRING.snappy);
  const whip = pop(frame, fps, 166, SPRING.camera);
  const approveArrive = zoomSeamIn(Math.max(0, frame - 216), 28, 'pull', 10);
  const checksIn = pop(frame, fps, 236, SPRING.snappy);

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${-whip * 1920}px)` }}>
        <div style={{ width: 1680 }}>
          <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 18 }}>
            <div className="font-mono" style={{ fontSize: 22, color: BLUE, fontWeight: 700, letterSpacing: 2 }}>
              LIVE EDITABLE DIFF · SRC/SESSION.TS
            </div>
            <div className="font-mono" style={{ display: 'flex', gap: 10, fontSize: 15.5 }}>
              <span style={{ padding: '6px 14px', borderRadius: 10, backgroundColor: 'rgba(255,255,255,0.86)', border: '1px solid rgba(15,23,42,0.1)', color: INK, fontWeight: 700 }}>Edit</span>
              <span style={{ padding: '6px 14px', borderRadius: 10, backgroundColor: 'rgba(255,255,255,0.6)', border: '1px solid rgba(15,23,42,0.08)', color: MUTED }}>↑ Prev / ↓ Next Change</span>
              <span style={{ padding: '6px 14px', borderRadius: 10, backgroundColor: alpha(VIOLET, 10), border: `1px solid ${alpha(VIOLET, 26)}`, color: VIOLET, fontWeight: 600 }}>+ Add to Agent Draft</span>
            </div>
          </div>

          <GlassCard radius={30}>
            <BorderBeam id="diff-edit" frame={frame} radius={30} colorFrom={BLUE} colorTo={GREEN} duration={150} opacity={0.72} />
            <div className="font-mono" style={{ fontSize: 35, lineHeight: 1.95, color: INK }}>
              <div style={{ padding: '10px 42px', color: MUTED }}>
                <span style={{ color: '#94a3b8', marginRight: 24 }}>41</span>import {'{ restoreScrollback }'} from &apos;./pty&apos;;
              </div>
              <div style={{ padding: '10px 42px', color: MUTED }}>
                <span style={{ color: '#94a3b8', marginRight: 24 }}>42</span>function reconnect() {'{'}
              </div>
              <div style={{ padding: '10px 42px', backgroundColor: alpha(RED, 9), color: RED, opacity: edited ? 0.55 : 1 }}>
                <span style={{ marginRight: 24 }}>43 -</span>
                <span style={{ textDecoration: edited ? 'line-through' : 'none' }}>  resetScrollback();</span>
              </div>
              <div style={{ padding: '12px 42px', backgroundColor: alpha(GREEN, 11), color: GREEN, fontWeight: 700 }}>
                <span style={{ marginRight: 24 }}>43 +</span>
                <span>  {edited ? 'restoreScrollback({ keepHistory: true });' : 'restoreScrollback();'}</span>
                <span style={{ display: 'inline-block', width: 5, height: 38, marginLeft: 6, verticalAlign: 'text-bottom', backgroundColor: GREEN, opacity: cursorOpacity(frame, false) }} />
              </div>
              <div style={{ padding: '10px 42px', color: MUTED }}>
                <span style={{ color: '#94a3b8', marginRight: 24 }}>44</span>  attachTerminal();
              </div>
            </div>
          </GlassCard>

          <div style={{ marginTop: 30, display: 'flex', alignItems: 'center', gap: 22 }}>
            <span className="font-mono" style={{ padding: '12px 24px', borderRadius: 14, backgroundColor: BLUE, color: '#ffffff', fontSize: 26, fontWeight: 800, boxShadow: '0 10px 26px rgba(0,113,227,0.28)' }}>⌘S</span>
            <span className="font-sans" style={{ fontSize: 34, fontWeight: 700, color: INK, opacity: saved }}>
              Saved directly to working tree.
            </span>
          </div>
        </div>
      </AbsoluteFill>

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', transform: `translateX(${(1 - whip) * 1920}px)` }}>
        <SilkCanvas tone="mint" />
        <div style={{ position: 'relative', textAlign: 'center', maxWidth: 1460 }}>
          <div className="font-mono" style={{ fontSize: 25, color: GREEN, fontWeight: 700, letterSpacing: 2 }}>
            GITHUB PULL REQUEST #128 · FEAT/RECONNECT
          </div>
          <div
            className="font-sans"
            style={{
              position: 'relative',
              marginTop: 22,
              fontSize: 184,
              fontWeight: 900,
              letterSpacing: -6,
              color: INK,
              lineHeight: 1,
              opacity: frame >= 216 ? approveArrive.opacity : 0,
              transform: frame >= 216 ? `scale(${approveArrive.scale})` : undefined,
              filter: frame >= 216 && approveArrive.blur > 0.2 ? `blur(${approveArrive.blur.toFixed(2)}px)` : undefined,
            }}
          >
            APPROVED<span style={{ color: GREEN }}>.</span>
            <LightSweep frame={frame} from={236} to={288} color="rgba(255,255,255,0.75)" width={220} />
          </div>
          <div className="font-sans" style={{ marginTop: 24, fontSize: 30, color: MUTED }}>
            在 Diff 旁直接审阅 PR Checks、回复讨论、提交审查 · 安全删分支自动备份
          </div>

          <div
            style={{
              marginTop: 36,
              display: 'inline-flex',
              gap: 14,
              opacity: checksIn,
              transform: `translateY(${(1 - checksIn) * 20}px)`,
            }}
          >
            {['macOS App', 'Web CI', 'PR Quality', 'Repository Hygiene'].map((check) => (
              <GlassCard key={check} radius={16} style={{ padding: '12px 22px', display: 'inline-flex', alignItems: 'center', gap: 10 }}>
                <CheckIcon size={18} color={GREEN} strokeWidth={2.8} />
                <span className="font-mono" style={{ fontSize: 19, fontWeight: 650, color: INK }}>{check}</span>
              </GlassCard>
            ))}
          </div>
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

const SubPersist = ({ frame, fps }: BeatProps) => {
  const slam = pop(frame, fps, 0, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      {/* Keep the outer studio light calm so this 1.3s beat never causes a full-screen dark flash. */}
      <SilkCanvas tone="mist" />
      <GlassCard
        dark
        radius={34}
        style={{
          width: 1480,
          padding: '74px 88px',
          textAlign: 'center',
          backgroundColor: 'rgba(15, 20, 30, 0.92)',
          transform: `scale(${mix(1.04, 1, slam)})`,
        }}
      >
        <BorderBeam id="persist-card" frame={frame} radius={34} colorFrom="#38bdf8" colorTo="#34d399" duration={120} opacity={0.85} />
        <div className="font-sans" style={{ fontSize: 116, fontWeight: 850, letterSpacing: -4, color: '#ffffff', lineHeight: 1.05 }}>
          Quit. Reopen.<br />
          <span style={{ color: '#38bdf8' }}>Still alive.</span>
        </div>
        <div className="font-mono" style={{ marginTop: 32, fontSize: 26, color: '#34d399', fontWeight: 600 }}>
          ● PID 3421 RECONNECTED · ZERO INTERRUPTED BUILDS
        </div>
      </GlassCard>
    </AbsoluteFill>
  );
};

const SubDone = ({ frame, fps }: BeatProps) => {
  const progress = ramp(frame, [0, 42]);
  const toast = pop(frame, fps, 40, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />
      <div style={{ position: 'absolute', left: 0, right: 0, top: 0, height: 10, backgroundColor: 'rgba(15,23,42,0.06)' }}>
        <div style={{ width: `${progress * 100}%`, height: '100%', backgroundColor: progress > 0.96 ? GREEN : BLUE }} />
      </div>
      <div style={{ position: 'relative', textAlign: 'center' }}>
        <div className="font-mono" style={{ fontSize: 23, fontWeight: 700, letterSpacing: 2.5, color: GREEN, marginBottom: 14 }}>
          OSC 9;4 · OUTPUT TRIGGERS · ⌘⇧U JUMP TO UNREAD
        </div>
        <div className="font-sans" style={{ fontSize: 156, fontWeight: 900, letterSpacing: -5, color: INK, lineHeight: 1 }}>
          DONE<span style={{ color: GREEN }}>.</span>
        </div>
        <div className="font-sans" style={{ marginTop: 18, fontSize: 30, color: MUTED }}>
          输出规则触发提醒 · ⌘⇧U 直达最新未读通知分屏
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
};

const SubProfiles = ({ frame, fps }: BeatProps) => {
  const flip = pop(frame, fps, 24, SPRING.snappy);
  const lilacBlend = ramp(frame, [18, 42]);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="mist" />
      <AbsoluteFill style={{ opacity: lilacBlend }}>
        <SilkCanvas tone="lilac" />
      </AbsoluteFill>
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
        <GlassCard radius={18} style={{ marginTop: 32, display: 'inline-flex', alignItems: 'center', gap: 16, padding: '14px 28px' }}>
          <span className="font-mono" style={{ fontSize: 20, color: MUTED }}>profile →</span>
          <span className="font-mono" style={{ fontSize: 20, fontWeight: 700, color: flip > 0.5 ? VIOLET : BLUE }}>
            {flip > 0.5 ? 'Catppuccin Latte · bar · RUST_LOG=info' : 'Zshell Pearl · block · NODE_ENV=dev'}
          </span>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};

// Beat 10 (3090–3330f / 4s): "NEVER LOST." — 3 rapid beats stitched with zero-flash OverlapTransition wipes.
export const BeatNeverLost = ({ frame, fps }: BeatProps) => {
  const OVERLAP = 14;
  if (frame < 80) {
    return <SubPersist frame={frame} fps={fps} />;
  }
  if (frame < 160) {
    const local = frame - 80;
    if (local < OVERLAP) {
      return (
        <OverlapTransition
          progress={local / OVERLAP}
          mode="wipe-left"
          outgoing={<SubPersist frame={79} fps={fps} />}
          incoming={<SubDone frame={local} fps={fps} />}
        />
      );
    }
    return <SubDone frame={local} fps={fps} />;
  }
  const local = frame - 160;
  if (local < OVERLAP) {
    return (
      <OverlapTransition
        progress={local / OVERLAP}
        mode="wipe-left"
        outgoing={<SubDone frame={79} fps={fps} />}
        incoming={<SubProfiles frame={local} fps={fps} />}
      />
    );
  }
  return <SubProfiles frame={local} fps={fps} />;
};

const THEME_WORLDS = [
  { name: 'Catppuccin Latte', cardBg: '#eff1f5', fg: '#4c4f69', accent: '#8839ef', green: '#40a02b', dark: false, cursor: 'bar' as const },
  { name: 'PaperColor Light', cardBg: '#fffef8', fg: '#262626', accent: '#0087af', green: '#008700', dark: false, cursor: 'block' as const },
  { name: 'Catppuccin Mocha', cardBg: '#181825', fg: '#cdd6f4', accent: '#cba6f7', green: '#a6e3a1', dark: true, cursor: 'underline' as const },
  { name: 'Zshell Pearl Glass', cardBg: '#ffffff', fg: '#111318', accent: '#0071e3', green: '#059669', dark: false, cursor: 'bar' as const },
] as const;

const ThemeWorldSlide = ({ index }: { index: number }) => {
  const world = THEME_WORLDS[index];
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      {/* Keep the outer studio backdrop softly luminous across all 4 themes so showcasing
          Catppuccin Mocha dark mode never strobes the full viewport black-to-white. */}
      <SilkCanvas tone="pearl" />
      <AbsoluteFill
        style={{
          backgroundImage: `radial-gradient(ellipse 74% 64% at 50% 50%, ${alpha(world.accent, world.dark ? 18 : 13)}, transparent 72%)`,
          pointerEvents: 'none',
        }}
      />
      <div style={{ width: 1520, position: 'relative' }}>
        <GlassCard
          dark={world.dark}
          radius={34}
          style={{
            backgroundColor: world.dark ? 'rgba(24, 24, 37, 0.94)' : 'rgba(255, 255, 255, 0.92)',
            overflow: 'hidden',
          }}
        >
          <div style={{ padding: '18px 28px', borderBottom: `1px solid ${world.dark ? 'rgba(255,255,255,0.1)' : 'rgba(15,23,42,0.08)'}`, display: 'flex', alignItems: 'center', gap: 10 }}>
            {['#ff5f57', '#febc2e', '#28c840'].map((c) => <span key={c} style={{ width: 13, height: 13, borderRadius: 999, backgroundColor: c }} />)}
            <span className="font-mono" style={{ marginLeft: 16, fontSize: 20, fontWeight: 700, letterSpacing: 2, color: world.accent }}>
              {world.name.toUpperCase()}
            </span>
            <span className="font-mono" style={{ marginLeft: 'auto', fontSize: 17, color: world.fg, opacity: 0.6 }}>
              JETBRAINS MONO + PINGFANG SC
            </span>
          </div>

          <div style={{ padding: '56px 76px', textAlign: 'center', backgroundColor: world.cardBg }}>
            <div
              className="font-mono"
              style={{
                display: 'inline-flex',
                alignItems: 'center',
                fontSize: 76,
                fontWeight: 700,
                letterSpacing: -2,
                color: world.fg,
                fontVariantLigatures: 'normal',
                fontFeatureSettings: '"liga" 1, "calt" 1, "zero" 1',
              }}
            >
              <span>ready !== null =&gt; <span style={{ color: world.green }}>ship()</span></span>
              <span
                style={{
                  display: 'inline-block',
                  marginLeft: 14,
                  width: world.cursor === 'bar' ? 7 : 40,
                  height: world.cursor === 'underline' ? 7 : 68,
                  alignSelf: world.cursor === 'underline' ? 'flex-end' : 'center',
                  borderRadius: world.cursor === 'bar' ? 4 : 3,
                  backgroundColor: world.accent,
                }}
              />
            </div>

            <div className="font-sans" style={{ marginTop: 32, fontSize: 34, fontWeight: 650, color: world.fg, opacity: 0.82 }}>
              实时主题 · 参数化快捷命令 · 17 种语言 · 原生 macOS 权限助手
            </div>

            <div style={{ marginTop: 34, display: 'inline-flex', gap: 14, alignItems: 'center' }}>
              {THEME_WORLDS.map((w, i) => (
                <span
                  key={w.name}
                  style={{
                    width: i === index ? 38 : 12,
                    height: 12,
                    borderRadius: 999,
                    backgroundColor: i === index ? w.accent : alpha(world.fg, 25),
                  }}
                />
              ))}
            </div>
          </div>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};

// Beat 11 (3330–3600f / 4.5s): Four live macOS themes sweeping smoothly across each other
// with OverlapTransition wipes — eliminating the abrupt dark-to-light brightness jump.
export const BeatKaleidoscope = ({ frame }: BeatProps) => {
  const slot = 66;
  const OVERLAP = 14;
  const index = Math.min(THEME_WORLDS.length - 1, Math.floor(frame / slot));
  const local = frame - index * slot;

  if (index > 0 && local < OVERLAP) {
    return (
      <OverlapTransition
        progress={local / OVERLAP}
        mode="wipe-left"
        outgoing={<ThemeWorldSlide index={index - 1} />}
        incoming={<ThemeWorldSlide index={index} />}
      />
    );
  }

  return <ThemeWorldSlide index={index} />;
};
