import { AbsoluteFill } from 'remotion';
import { GlassCard, SilkCanvas } from '../../components/GlassSurface';
import { BellIcon, BranchIcon, CheckIcon, GlobeIcon, SearchIcon } from '../../components/Icons';
import { AnimatedBeam, BorderBeam, LightSweep, OversizedCursor } from '../../components/MotionPrimitives';
import { cutCurveIn, cutCurveOut, during, linear, mix, pop, ramp, SPRING, zoomSeamIn } from '../../lib/motion';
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
// step checkmarks, active CLI BorderBeam, and crisp viewfinder shutter capture.
export const BeatBrowserHero = ({ frame, fps }: BeatProps) => {
  const headlineOut = ramp(frame, [58, 80], [1, 0]);
  const stageIn = pop(frame, fps, 64, SPRING.camera);
  const drift = ramp(frame, [68, 480]);

  const query = 'terminal'.slice(0, typedLength('terminal', frame, 168, 224));
  const clicked = frame >= 252;
  const clickPress = during(frame, 250, 266, 4);
  const shutter = during(frame, 326, 352, 5);
  const captured = pop(frame, fps, 336, SPRING.snappy);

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

            {/* OversizedCursor executes +browser fill focus and #submit click causally */}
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
              <div className="font-mono" style={{ position: 'absolute', right: 22, bottom: 22, padding: '12px 22px', borderRadius: 14, backgroundColor: INK, color: '#ffffff', fontSize: 21, fontWeight: 700, boxShadow: '0 14px 36px rgba(15,23,42,0.28)' }}>
                ✓ /tmp/page.png · 1920×1080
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

// Beat 7 (2070–2400f / 5.5s): "YOU DECIDE." — stomp -> composed 3-tier macOS Approval Workspace
// with OversizedCursor causally clicking Allow -> Approved + Prompt Queue + 0.1.20 Context Draft.
export const BeatAiDecide = ({ frame, fps }: BeatProps) => {
  const stomp = [
    { from: 0, to: 22, text: 'AGENTS', dark: false, fg: INK },
    { from: 22, to: 44, text: 'RUN', dark: false, fg: INK },
    { from: 44, to: 72, text: 'PARALLEL.', dark: true, fg: '#ffffff' },
    { from: 72, to: 118, text: 'YOU DECIDE.', dark: false, fg: INK },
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

  const local = frame - 118;
  const enter = pop(local, fps, 0, SPRING.snappy);
  // Click occurs at local frame 84 (global catalog beat frame 202), flipping Allow -> Approved same-frame!
  const clickAt = 84;
  const press = during(local, clickAt - 4, clickAt + 12, 4);
  const approved = pop(local, fps, clickAt, SPRING.bouncy);
  const queueIn = pop(local, fps, 108, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />

      <div style={{ position: 'relative', width: 1460, display: 'flex', flexDirection: 'column', gap: 22, transform: `scale(${mix(0.94, 1, enter)})` }}>
        {/* Top live multi-agent fleet status bar giving context for why approval matters */}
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

        {/* Center Hero Approval Card */}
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

        {/* Bottom Dock: Prompt Queue + Agent Context Draft */}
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

      {/* OversizedCursor enters physically from below, clicks Allow at local=84, then glides aside */}
      <OversizedCursor
        frame={local}
        size={72}
        rippleColor={GREEN}
        waypoints={[
          { at: 36, x: 1310, y: 1150 },
          { at: 74, x: 1360, y: 540, ease: 'out' },
          { at: 102, x: 1360, y: 540 },
          { at: 150, x: 1740, y: 820, ease: 'out' },
        ]}
        clicks={[clickAt]}
      />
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

// Beat 9 (2730–3090f / 6s): Rich Live Editable Diff (with 0.1.20 toolbar & fixed strikethrough)
// -> Whip-Pan -> Inverse Zoom APPROVED. + 0.1.20 GitHub PR Checks panel.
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

          {/* 0.1.20 GitHub PR Checks strip inside the Git panel */}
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

// Beat 10 (3090–3330f / 4s): "NEVER LOST." — 3 rapid Cut-the-Curve beats covering
// session persistence, OSC 9;4 + 0.1.20 output-trigger notifications (⌘⇧U), and Auto Profiles.
export const BeatNeverLost = ({ frame, fps }: BeatProps) => {
  if (frame < 80) {
    const slam = pop(frame, fps, 0, SPRING.snappy);
    const out = cutCurveOut(frame, 68, 12, 180, -1);
    return (
      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          overflow: 'hidden',
          opacity: out.opacity,
          transform: out.offset !== 0 ? `translateX(${out.offset}px)` : undefined,
        }}
      >
        <SilkCanvas tone="graphite" />
        <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(1.08, 1, slam)})` }}>
          <div className="font-sans" style={{ fontSize: 128, fontWeight: 850, letterSpacing: -4, color: '#ffffff', lineHeight: 1.04 }}>
            Quit. Reopen.<br />
            <span style={{ color: '#38bdf8' }}>Still alive.</span>
          </div>
          <div className="font-mono" style={{ marginTop: 32, fontSize: 28, color: '#34d399', fontWeight: 600 }}>
            ● PID 3421 RECONNECTED · ZERO INTERRUPTED BUILDS
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  if (frame < 160) {
    const local = frame - 80;
    const enter = cutCurveIn(local, 12, 180, -1);
    const out = cutCurveOut(local, 68, 12, 180, -1);
    const progress = ramp(local, [0, 42]);
    const toast = pop(local, fps, 40, SPRING.snappy);
    const tx = enter.offset + out.offset;
    return (
      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          opacity: Math.min(enter.opacity, out.opacity),
          transform: tx !== 0 ? `translateX(${tx}px)` : undefined,
        }}
      >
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
  }

  const local = frame - 160;
  const enter = cutCurveIn(local, 12, 180, -1);
  const flip = pop(local, fps, 24, SPRING.snappy);
  return (
    <AbsoluteFill
      style={{
        alignItems: 'center',
        justifyContent: 'center',
        overflow: 'hidden',
        opacity: enter.opacity,
        transform: enter.offset !== 0 ? `translateX(${enter.offset}px)` : undefined,
      }}
    >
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

// Beat 11 (3330–3600f / 4.5s): Full macOS Theme Showcase with Rack-Focus Blur-Cut lens breathing
// across four live palettes before smoothly handing off into BentoGrid.
export const BeatKaleidoscope = ({ frame, fps }: BeatProps) => {
  const worlds = [
    { name: 'Catppuccin Latte', bg: '#e6e9ef', cardBg: '#eff1f5', fg: '#4c4f69', accent: '#8839ef', green: '#40a02b', dark: false, cursor: 'bar' as const },
    { name: 'PaperColor Light', bg: '#f4f1e6', cardBg: '#fffef8', fg: '#262626', accent: '#0087af', green: '#008700', dark: false, cursor: 'block' as const },
    { name: 'Catppuccin Mocha', bg: '#11111b', cardBg: '#181825', fg: '#cdd6f4', accent: '#cba6f7', green: '#a6e3a1', dark: true, cursor: 'underline' as const },
    { name: 'Zshell Pearl Glass', bg: '#edf1f8', cardBg: '#ffffff', fg: '#111318', accent: '#0071e3', green: '#059669', dark: false, cursor: 'bar' as const },
  ];

  const slot = 66;
  const index = Math.min(worlds.length - 1, Math.floor(frame / slot));
  const world = worlds[index];
  const local = frame - index * slot;

  // Rack-Focus Blur-Cut: subtle lens-breathing blur spike on theme swaps (HyperFrames §5).
  const rackIn = local < 10 ? 1 - local / 10 : 0;
  const rackOut = index < worlds.length - 1 && local > slot - 8 ? (local - (slot - 8)) / 8 : 0;
  const rackBlur = Math.max(rackIn, rackOut) * 8;
  const lensScale = 1 + Math.max(rackIn, rackOut) * 0.04;
  const settle = pop(local, fps, 0, { damping: 24, mass: 0.7, stiffness: 240 });

  return (
    <AbsoluteFill style={{ backgroundColor: world.bg, alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <div
        style={{
          width: 1520,
          transform: `scale(${mix(0.97, 1, settle) * lensScale})`,
          filter: rackBlur > 0.2 ? `blur(${rackBlur.toFixed(2)}px)` : undefined,
        }}
      >
        <GlassCard
          dark={world.dark}
          radius={34}
          style={{
            backgroundColor: world.dark ? 'rgba(24, 24, 37, 0.92)' : 'rgba(255, 255, 255, 0.90)',
            overflow: 'hidden',
          }}
        >
          {/* Mini macOS titlebar inside theme showcase */}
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

            {/* Theme swatch indicator strip */}
            <div style={{ marginTop: 34, display: 'inline-flex', gap: 14, alignItems: 'center' }}>
              {worlds.map((w, i) => (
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
