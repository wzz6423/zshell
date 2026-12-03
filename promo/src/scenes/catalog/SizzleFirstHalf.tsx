import { AbsoluteFill, Img } from 'remotion';
import icon from '../../../../web/public/zshell-icon.png';
import { GlassCard, SilkCanvas } from '../../components/GlassSurface';
import { FolderIcon, LockIcon, SearchIcon, ShieldIcon, TerminalIcon } from '../../components/Icons';
import { BorderBeam, LightSweep, OverlapTransition, OversizedCursor } from '../../components/MotionPrimitives';
import { mix, pop, ramp, SPRING, waterfallArrival } from '../../lib/motion';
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

// Beat 1 (0–270f / 4.5s): Smooth overlapping kinetic typography -> Waterfall bilingual lockup.
// Uses a continuous pearl silk canvas with overlapping phrase crossfades so zero blank frames
// or abrupt dark-box luminance jumps ever occur.
export const BeatOpener = ({ frame, fps }: BeatProps) => {
  const phrases = [
    { from: 0, to: 30, text: 'ONE', badge: false, fg: INK },
    { from: 22, to: 56, text: 'WINDOW.', badge: true, fg: BLUE },
    { from: 48, to: 84, text: 'ZERO', badge: false, fg: INK },
    { from: 76, to: 118, text: 'FRICTION.', badge: false, fg: BLUE },
  ] as const;

  const lockupStart = 108;
  const lockupLocal = Math.max(0, frame - lockupStart);
  const lockupReveal = ramp(frame, [lockupStart, lockupStart + 18]);
  const line1 = waterfallArrival(lockupLocal, 0, 0, 'heavy');
  const line2 = waterfallArrival(lockupLocal, 6, 1, 'normal');
  const pill = pop(lockupLocal, fps, 14, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />
      {lockupReveal > 0.005 ? (
        <AbsoluteFill style={{ opacity: lockupReveal }}>
          <SilkCanvas tone="mist" />
        </AbsoluteFill>
      ) : null}

      {phrases.map((w, idx) => {
        if (frame < w.from || frame >= w.to) return null;
        const enter = idx === 0 ? 1 : ramp(frame, [w.from, w.from + 9]);
        const exit = ramp(frame, [w.to - 10, w.to], [1, 0]);
        const opacity = Math.min(enter, exit);
        const yIn = idx === 0 ? 0 : (1 - enter) * 24;
        const yOut = (1 - exit) * -28;
        const scale = mix(1.06, 1, enter) * mix(0.96, 1, exit);
        return (
          <div
            key={w.text}
            className="font-sans"
            style={{
              position: 'absolute',
              fontSize: w.badge ? 186 : 206,
              fontWeight: 850,
              letterSpacing: -7.5,
              lineHeight: 1.05,
              color: w.fg,
              backgroundColor: w.badge ? alpha(BLUE, 10) : 'transparent',
              border: w.badge ? `2px solid ${alpha(BLUE, 26)}` : undefined,
              padding: w.badge ? '14px 62px' : 0,
              borderRadius: w.badge ? 42 : 0,
              boxShadow: w.badge ? '0 24px 64px rgba(0, 113, 227, 0.12)' : undefined,
              opacity,
              transform: `translateY(${yIn + yOut}px) scale(${scale})`,
            }}
          >
            {w.text}
          </div>
        );
      })}

      {frame >= lockupStart ? (
        <div style={{ position: 'relative', textAlign: 'center', padding: '16px 40px', opacity: lockupReveal }}>
          <div style={{ overflow: 'hidden' }}>
            <div
              className="font-sans"
              style={{
                fontSize: 136,
                fontWeight: 850,
                letterSpacing: -4,
                color: INK,
                lineHeight: 1.08,
                opacity: line1.opacity,
                transform: `translateY(${line1.y}px)`,
              }}
            >
              终端在中心。
            </div>
          </div>
          <div style={{ overflow: 'hidden', marginTop: 18 }}>
            <div
              className="font-mono"
              style={{
                fontSize: 30,
                letterSpacing: 5,
                color: BLUE,
                fontWeight: 700,
                opacity: line2.opacity,
                transform: `translateY(${line2.y}px)`,
              }}
            >
              LOCAL · OPENSSH · NATIVE MACOS
            </div>
          </div>
          <div
            style={{
              marginTop: 34,
              display: 'inline-flex',
              gap: 14,
              opacity: pill,
              transform: `translateY(${(1 - pill) * 18}px)`,
            }}
          >
            {['Ghostty + Alacritty', 'Sidebar Search', '60 fps Native AppKit'].map((tag) => (
              <span
                key={tag}
                className="font-mono"
                style={{
                  padding: '9px 18px',
                  borderRadius: 999,
                  fontSize: 18,
                  fontWeight: 600,
                  color: INK,
                  backgroundColor: 'rgba(255, 255, 255, 0.82)',
                  border: '1px solid rgba(15, 23, 42, 0.08)',
                  boxShadow: '0 10px 26px rgba(15, 23, 42, 0.06)',
                }}
              >
                {tag}
              </span>
            ))}
          </div>
          <LightSweep frame={lockupLocal} from={18} to={76} color="rgba(255, 255, 255, 0.72)" width={220} />
        </div>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 2 (270–630f / 6s): Architectural "SPLIT" parts to reveal a richly populated Zshell workspace
// with sidebar workspace search (0.1.20), local dev server, test runner, and OpenSSH split.
export const BeatSplit = ({ frame, fps }: BeatProps) => {
  const crack = pop(frame, fps, 24, { damping: 26, mass: 0.9, stiffness: 145 });
  const hairline = Math.min(ramp(frame, [8, 24]), ramp(frame, [38, 56], [1, 0]));
  const splitDown = pop(frame, fps, 148, SPRING.snappy);
  const sshPulse = pop(frame, fps, 214, SPRING.snappy);
  const keySlam = Math.min(ramp(frame, [18, 24]), ramp(frame, [42, 58], [1, 0]));
  const drift = ramp(frame, [36, 360]);
  const filterQuery = 'devbox'.slice(0, typedLength('devbox', frame, 178, 214));

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2200 }}>
      <SilkCanvas tone="mist" />

      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          opacity: ramp(frame, [20, 40]),
          transform: `scale(${mix(0.90, 1.0, crack) + drift * 0.025}) rotateX(${mix(10, 2.5, crack)}deg) rotateY(${mix(-5, 2, drift)}deg)`,
        }}
      >
        <GlassCard radius={26} style={{ width: 1680, height: 840, display: 'flex', flexDirection: 'column' }}>
          <BorderBeam id="split-hero" frame={frame} radius={26} colorFrom={BLUE} colorTo={VIOLET} duration={160} opacity={0.75} />

          {/* Frosted Glass Titlebar */}
          <div style={{ height: 52, padding: '0 22px', borderBottom: '1px solid rgba(15,23,42,0.08)', display: 'flex', alignItems: 'center', gap: 10, backgroundColor: 'rgba(241, 245, 251, 0.72)' }}>
            {['#ff5f57', '#febc2e', '#28c840'].map((c) => (
              <span key={c} style={{ width: 13, height: 13, borderRadius: 999, backgroundColor: c }} />
            ))}
            <span className="font-mono" style={{ marginLeft: 16, fontSize: 17, color: INK, fontWeight: 600 }}>
              atlas <span style={{ color: MUTED, fontWeight: 500 }}>· feat/reconnect</span>
            </span>
            <span
              className="font-mono"
              style={{
                marginLeft: 'auto',
                padding: '5px 14px',
                borderRadius: 999,
                fontSize: 15,
                fontWeight: 600,
                color: GREEN,
                backgroundColor: alpha(GREEN, 12),
                border: `1px solid ${alpha(GREEN, 28)}`,
                opacity: sshPulse,
                transform: `scale(${0.9 + sshPulse * 0.1})`,
              }}
            >
              ● devbox · ~/.ssh/config connected
            </span>
          </div>

          <div style={{ flex: 1, display: 'flex', minHeight: 0 }}>
            {/* Compact Sidebar showcasing 0.1.20 Workspace Search */}
            <div style={{ width: 256, padding: 14, borderRight: '1px solid rgba(15,23,42,0.08)', backgroundColor: 'rgba(244, 247, 252, 0.72)', display: 'flex', flexDirection: 'column', gap: 6 }}>
              <div
                className="font-mono"
                style={{
                  display: 'flex',
                  alignItems: 'center',
                  gap: 8,
                  padding: '8px 11px',
                  borderRadius: 10,
                  fontSize: 14,
                  backgroundColor: 'rgba(255,255,255,0.92)',
                  border: `1px solid ${filterQuery ? alpha(BLUE, 45) : 'rgba(15,23,42,0.10)'}`,
                  color: filterQuery ? INK : MUTED,
                }}
              >
                <SearchIcon size={14} color={filterQuery ? BLUE : MUTED} />
                <span>{filterQuery || 'Search projects & tabs'}</span>
              </div>
              <div className="font-sans" style={{ marginTop: 8, padding: '0 8px', fontSize: 11.5, fontWeight: 700, letterSpacing: 1.2, color: '#94a3b8' }}>PROJECTS</div>
              {[
                { name: 'atlas', sub: '3 panes · zsh', active: !filterQuery, tone: BLUE },
                { name: 'devbox (SSH)', sub: 'Ubuntu · remote', active: Boolean(filterQuery), tone: VIOLET },
                { name: 'docs-site', sub: 'main · clean', active: false, tone: TEAL },
              ].map((proj) => (
                <div
                  key={proj.name}
                  style={{
                    padding: '9px 11px',
                    borderRadius: 10,
                    backgroundColor: proj.active ? alpha(proj.tone, 11) : 'transparent',
                    border: `1px solid ${proj.active ? alpha(proj.tone, 26) : 'transparent'}`,
                  }}
                >
                  <div className="font-sans" style={{ display: 'flex', alignItems: 'center', gap: 8, fontSize: 15, fontWeight: proj.active ? 700 : 500, color: INK }}>
                    <FolderIcon size={15} color={proj.tone} />
                    {proj.name}
                  </div>
                  <div className="font-mono" style={{ marginLeft: 23, marginTop: 2, fontSize: 12.5, color: MUTED }}>{proj.sub}</div>
                </div>
              ))}
              <div style={{ marginTop: 'auto', padding: '10px 12px', borderRadius: 12, backgroundColor: 'rgba(255,255,255,0.75)', border: '1px solid rgba(15,23,42,0.07)' }}>
                <div className="font-mono" style={{ fontSize: 12, fontWeight: 700, color: BLUE }}>QUICK SHORTCUTS</div>
                <div className="font-mono" style={{ marginTop: 6, fontSize: 12.5, color: MUTED, lineHeight: 1.65 }}>
                  ⌘P Command Palette<br />
                  ⌘O Quick Launch<br />
                  ⌘D Split Right
                </div>
              </div>
            </div>

            {/* Active Multi-Pane Terminal Layout */}
            <div style={{ flex: 1, display: 'flex', gap: 16, padding: 18 }}>
              <div
                className="font-mono"
                style={{
                  position: 'relative',
                  flex: 1.12,
                  borderRadius: 18,
                  padding: 26,
                  backgroundColor: 'rgba(255, 255, 255, 0.88)',
                  border: `1.5px solid ${alpha(BLUE, 38)}`,
                  boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.95), 0 12px 32px rgba(15,23,42,0.06)',
                  fontSize: 22,
                  lineHeight: 1.78,
                  color: INK,
                }}
              >
                <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', fontSize: 16, color: MUTED, marginBottom: 14, paddingBottom: 10, borderBottom: '1px solid rgba(15,23,42,0.07)' }}>
                  <span style={{ display: 'inline-flex', alignItems: 'center', gap: 8 }}>
                    <TerminalIcon size={16} color={BLUE} />
                    ~/src/atlas <span style={{ color: VIOLET, fontWeight: 700 }}>feat/reconnect</span>
                  </span>
                  <span style={{ color: BLUE, fontWeight: 700 }}>ACTIVE PANE</span>
                </div>
                <div><span style={{ color: BLUE, fontWeight: 700 }}>›</span> bun run dev</div>
                <div style={{ color: GREEN, marginTop: 4, fontWeight: 700 }}>VITE v6.2 ready in 142 ms</div>
                <div style={{ color: MUTED, marginTop: 4 }}>➜ Local:   <span style={{ color: BLUE, fontWeight: 600 }}>http://localhost:3000/</span></div>
                <div style={{ color: MUTED }}>➜ Network: use --host to expose</div>
                <div style={{ marginTop: 18, padding: '14px 16px', borderRadius: 12, backgroundColor: 'rgba(241, 245, 251, 0.85)', fontSize: 17.5, lineHeight: 1.7 }}>
                  <div style={{ color: MUTED }}>14:02:11 [vite] hmr update <span style={{ color: INK, fontWeight: 600 }}>src/session.ts</span></div>
                  <div style={{ color: GREEN, fontWeight: 600 }}>14:02:11 [vite] page reload clean (8 ms)</div>
                </div>
                <div style={{ marginTop: 22, display: 'flex', gap: 10 }}>
                  <span style={{ padding: '7px 14px', borderRadius: 10, fontSize: 15, fontWeight: 650, backgroundColor: alpha(BLUE, 10), color: BLUE }}>⌘P Command Palette</span>
                  <span style={{ padding: '7px 14px', borderRadius: 10, fontSize: 15, fontWeight: 650, backgroundColor: alpha(VIOLET, 10), color: VIOLET }}>⌘O Quick Launch</span>
                </div>
              </div>

              <div style={{ flex: 1, display: 'flex', flexDirection: 'column', gap: 16 }}>
                <div
                  className="font-mono"
                  style={{
                    flex: 1,
                    borderRadius: 18,
                    padding: 24,
                    backgroundColor: 'rgba(255, 255, 255, 0.84)',
                    border: '1px solid rgba(15,23,42,0.09)',
                    boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.95)',
                    fontSize: 20,
                    lineHeight: 1.7,
                    color: INK,
                  }}
                >
                  <div style={{ fontSize: 15, color: MUTED, fontWeight: 600, marginBottom: 10 }}>tests · split right (⌘D)</div>
                  <div><span style={{ color: BLUE, fontWeight: 700 }}>›</span> bun test --bail</div>
                  <div style={{ color: MUTED, fontSize: 17, marginTop: 6 }}>✓ session/reconnect.test.ts (18 tests)</div>
                  <div style={{ color: MUTED, fontSize: 17 }}>✓ pty/scrollback.test.ts (19 tests)</div>
                  <div style={{ color: GREEN, fontWeight: 700, marginTop: 8 }}>✓ 37 pass · 0 fail · 1.28 s</div>
                </div>

                {splitDown > 0.01 ? (
                  <div
                    className="font-mono"
                    style={{
                      flex: splitDown,
                      borderRadius: 18,
                      padding: 22,
                      backgroundColor: 'rgba(255, 255, 255, 0.86)',
                      border: `1.5px solid ${alpha(VIOLET, 34)}`,
                      boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.95)',
                      fontSize: 19,
                      lineHeight: 1.65,
                      color: INK,
                      opacity: Math.min(1, splitDown * 1.5),
                      overflow: 'hidden',
                    }}
                  >
                    <div style={{ fontSize: 15, color: VIOLET, fontWeight: 700, marginBottom: 8 }}>devbox · OpenSSH (⌘⇧D)</div>
                    <div style={{ color: MUTED }}>[ssh] Host devbox resolved from ~/.ssh/config</div>
                    <div style={{ color: INK }}>› zshell-server status --json</div>
                    <div style={{ color: GREEN, fontWeight: 700 }}>[ready] Persistent remote session attached</div>
                  </div>
                ) : null}
              </div>
            </div>
          </div>
        </GlassCard>
      </AbsoluteFill>

      {/* Architectural "SPLIT" doors parting cleanly */}
      {crack < 0.995 ? (
        <>
          <AbsoluteFill
            style={{
              backgroundColor: '#edf1f8',
              clipPath: 'inset(0 50% 0 0)',
              transform: `translateX(${-crack * 1020}px)`,
              alignItems: 'center',
              justifyContent: 'center',
            }}
          >
            <div className="font-sans" style={{ fontSize: 230, fontWeight: 900, letterSpacing: -8, color: INK }}>SPLIT</div>
          </AbsoluteFill>
          <AbsoluteFill
            style={{
              backgroundColor: '#edf1f8',
              clipPath: 'inset(0 0 0 50%)',
              transform: `translateX(${crack * 1020}px)`,
              alignItems: 'center',
              justifyContent: 'center',
            }}
          >
            <div className="font-sans" style={{ fontSize: 230, fontWeight: 900, letterSpacing: -8, color: INK }}>SPLIT</div>
          </AbsoluteFill>
        </>
      ) : null}

      {hairline > 0.01 ? (
        <div
          style={{
            position: 'absolute',
            left: '50%',
            top: '12%',
            bottom: '12%',
            width: 2,
            marginLeft: -1,
            backgroundColor: BLUE,
            opacity: hairline * 0.8,
          }}
        />
      ) : null}

      {keySlam > 0.01 ? (
        <GlassCard
          radius={18}
          style={{
            position: 'absolute',
            right: 92,
            bottom: 68,
            padding: '16px 32px',
            opacity: keySlam,
            transform: `scale(${0.88 + keySlam * 0.12})`,
          }}
        >
          <span className="font-mono" style={{ fontSize: 32, fontWeight: 800, color: BLUE }}>⌘ D</span>
        </GlassCard>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 3 (630–930f / 5s): Keyboard-First Macro Close-Up — zsh completion + Keyboard Hints + 0.1.20 Copy Mode.
export const BeatHints = ({ frame, fps }: BeatProps) => {
  const typed = 'git ch'.slice(0, typedLength('git ch', frame, 8, 42));
  const accepted = frame >= 76;
  const tabSlam = Math.min(ramp(frame, [44, 52]), ramp(frame, [70, 84], [1, 0]));
  const hintsOn = pop(frame, fps, 108, SPRING.bouncy);
  const copyModeOn = pop(frame, fps, 178, SPRING.snappy);
  const selectSweep = ramp(frame, [194, 248]);
  const pan = ramp(frame, [0, 300]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2000 }}>
      <SilkCanvas tone="pearl" />

      {/* Properly framed architectural watermark — never clipped at top/right edges */}
      <div
        className="font-sans"
        style={{
          position: 'absolute',
          left: 0,
          right: 0,
          top: 46,
          textAlign: 'center',
          fontSize: 184,
          fontWeight: 900,
          letterSpacing: -8,
          color: 'rgba(15, 23, 42, 0.04)',
          whiteSpace: 'nowrap',
          transform: `translateX(${mix(28, -28, pan)}px)`,
        }}
      >
        KEYBOARD FIRST
      </div>

      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          transform: `scale(${mix(0.96, 1.03, pan)}) rotateX(${mix(7, 3, pan)}deg) rotateY(${mix(5, -2.5, pan)}deg)`,
        }}
      >
        <GlassCard radius={34} style={{ width: 1600, padding: '56px 68px' }}>
          <BorderBeam id="hints-card" frame={frame} radius={34} colorFrom={BLUE} colorTo={AMBER} duration={150} opacity={0.68} />

          <div className="font-mono" style={{ fontSize: 40, lineHeight: 1.75, color: INK }}>
            <div style={{ fontSize: 21, color: MUTED, marginBottom: 22, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
              <span>~/src/atlas <span style={{ color: VIOLET, fontWeight: 700 }}>{accepted ? 'feat/reconnect' : 'main'}</span></span>
              <span style={{ display: 'inline-flex', gap: 12, alignItems: 'center' }}>
                <span style={{ padding: '5px 14px', borderRadius: 999, fontSize: 16, fontWeight: 700, color: BLUE, backgroundColor: alpha(BLUE, 10) }}>
                  ZSH COMPLETIONS
                </span>
                <span
                  style={{
                    padding: '5px 14px',
                    borderRadius: 999,
                    fontSize: 16,
                    fontWeight: 700,
                    color: copyModeOn > 0.3 ? '#ffffff' : AMBER,
                    backgroundColor: copyModeOn > 0.3 ? INK : alpha(AMBER, 12),
                  }}
                >
                  {copyModeOn > 0.3 ? 'COPY MODE · SHIFT+ARROWS' : '⌘⇧H HINTS'}
                </span>
              </span>
            </div>

            <div style={{ fontWeight: 600 }}>
              <span style={{ color: BLUE }}>› </span>
              {accepted ? 'git checkout feat/reconnect' : typed}
              {!accepted ? <span style={{ color: '#94a3b8' }}>eckout feat/reconnect</span> : null}
              <span
                style={{
                  display: 'inline-block',
                  width: 5,
                  height: 44,
                  marginLeft: 4,
                  verticalAlign: 'text-bottom',
                  backgroundColor: BLUE,
                  opacity: cursorOpacity(frame, frame < 42),
                }}
              />
            </div>

            <div style={{ marginTop: 32, paddingTop: 28, borderTop: '1.5px solid rgba(15,23,42,0.08)', fontSize: 36 }}>
              <div style={{ display: 'flex', alignItems: 'center', gap: 16 }}>
                <span style={{ color: MUTED }}>Local:</span>
                <span style={{ color: BLUE, textDecoration: 'underline', textUnderlineOffset: 6 }}>http://localhost:3000</span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 26, fontWeight: 800, backgroundColor: '#fef3c7', color: AMBER, border: `1.5px solid ${alpha(AMBER, 45)}`, opacity: hintsOn * (1 - copyModeOn * 0.65), transform: `scale(${0.6 + hintsOn * 0.4})` }}>A</span>
              </div>

              <div style={{ marginTop: 18, display: 'flex', alignItems: 'center', gap: 16, position: 'relative' }}>
                <span
                  style={{
                    position: 'relative',
                    padding: '3px 14px',
                    borderRadius: 10,
                    fontWeight: 700,
                    backgroundImage: `linear-gradient(90deg, ${alpha(BLUE, 20)} ${selectSweep * 100}%, transparent ${selectSweep * 100}%)`,
                    boxShadow: selectSweep > 0.05 ? `inset 0 0 0 1.5px ${alpha(BLUE, 45 * selectSweep)}` : undefined,
                  }}
                >
                  src/session.ts:43:7
                </span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 26, fontWeight: 800, backgroundColor: '#fef3c7', color: AMBER, border: `1.5px solid ${alpha(AMBER, 45)}`, opacity: hintsOn * (1 - copyModeOn * 0.65), transform: `scale(${0.6 + hintsOn * 0.4})` }}>S</span>
                <span style={{ marginLeft: 14, color: MUTED }}>7c48a91</span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 26, fontWeight: 800, backgroundColor: '#fef3c7', color: AMBER, border: `1.5px solid ${alpha(AMBER, 45)}`, opacity: hintsOn * (1 - copyModeOn * 0.65), transform: `scale(${0.6 + hintsOn * 0.4})` }}>F</span>
              </div>
            </div>

            <div
              className="font-sans"
              style={{
                marginTop: 32,
                display: 'inline-flex',
                alignItems: 'center',
                gap: 14,
                padding: '12px 26px',
                borderRadius: 999,
                fontSize: 24,
                fontWeight: 700,
                backgroundColor: INK,
                color: '#ffffff',
                opacity: copyModeOn,
                transform: `translateY(${(1 - copyModeOn) * 14}px)`,
              }}
            >
              <span style={{ color: '#34d399' }}>✓</span> Copy Mode · navigate &amp; copy scrollback with keyboard (⌘C)
            </div>
          </div>
        </GlassCard>
      </AbsoluteFill>

      {tabSlam > 0.01 ? (
        <GlassCard radius={18} style={{ position: 'absolute', right: 120, top: 104, padding: '16px 34px', opacity: tabSlam, transform: `scale(${0.88 + tabSlam * 0.12})` }}>
          <span className="font-mono" style={{ fontSize: 30, fontWeight: 800, color: INK }}>Tab ⇥</span>
        </GlassCard>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 4 (930–1230f / 5s): Space Black Contrast Beat — Causal Spotlight Secret Redaction.
export const BeatRedact = ({ frame, fps }: BeatProps) => {
  const sweep = ramp(frame, [46, 134]);
  const redacted2 = sweep >= 0.44;
  const redacted1 = sweep >= 0.62;
  const stamp = pop(frame, fps, 118, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="graphite" />

      <div style={{ width: 1660, position: 'relative' }}>
        <GlassCard dark radius={30} style={{ padding: '54px 62px' }}>
          {sweep > 0.01 && sweep < 0.99 ? (
            <>
              <div
                style={{
                  position: 'absolute',
                  top: 0,
                  bottom: 0,
                  left: `calc(${sweep * 100}% - 90px)`,
                  width: 92,
                  background: 'linear-gradient(90deg, transparent, rgba(56, 189, 248, 0.22))',
                  pointerEvents: 'none',
                  zIndex: 4,
                }}
              />
              <div
                style={{
                  position: 'absolute',
                  top: 0,
                  bottom: 0,
                  left: `${sweep * 100}%`,
                  width: 2.5,
                  backgroundColor: '#e0f2fe',
                  boxShadow: '0 0 28px rgba(56, 189, 248, 0.85)',
                  zIndex: 5,
                }}
              />
            </>
          ) : null}

          <div className="font-mono" style={{ fontSize: 38, lineHeight: 1.9, color: '#f1f5f9' }}>
            <div>
              <span style={{ color: '#94a3b8' }}>› </span>curl -H &quot;Authorization:{' '}
              {redacted1 ? (
                <span style={{ display: 'inline-block', backgroundColor: '#ffffff', color: INK, fontWeight: 800, padding: '2px 16px', margin: '0 4px', borderRadius: 10 }}>
                  [REDACTED]
                </span>
              ) : (
                <span style={{ color: '#fca5a5' }}>Bearer eyJhbGciOiJIUzI1NiJ9…</span>
              )}
              &quot;
            </div>
            <div style={{ marginTop: 10, color: '#94a3b8' }}>
              HTTP/2 200 · token=
              {redacted2 ? (
                <span style={{ display: 'inline-block', backgroundColor: '#ffffff', color: INK, fontWeight: 800, padding: '2px 16px', marginLeft: 6, borderRadius: 10 }}>
                  [REDACTED]
                </span>
              ) : (
                <span style={{ color: '#fcd34d' }}>ghp_9xK2mP7qR4vW8zL1…</span>
              )}
            </div>
          </div>
        </GlassCard>

        <div
          style={{
            marginTop: 52,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            opacity: stamp,
            transform: `translateY(${(1 - stamp) * 26}px)`,
          }}
        >
          <div>
            <div className="font-sans" style={{ fontSize: 92, fontWeight: 850, letterSpacing: -3, color: '#ffffff', lineHeight: 1 }}>
              Share safely.
            </div>
            <div className="font-sans" style={{ marginTop: 14, fontSize: 30, color: '#cbd5e1' }}>
              本地自动脱敏预览 · 命令书签 · 面板只读锁定
            </div>
          </div>
          <div style={{ display: 'flex', gap: 16 }}>
            <GlassCard dark radius={18} style={{ padding: '16px 26px', display: 'inline-flex', alignItems: 'center', gap: 12 }}>
              <ShieldIcon size={26} color="#34d399" />
              <span className="font-mono" style={{ fontSize: 22, fontWeight: 600, color: '#ffffff' }}>2 secrets stripped</span>
            </GlassCard>
            <GlassCard dark radius={18} style={{ padding: '16px 26px', display: 'inline-flex', alignItems: 'center', gap: 12 }}>
              <LockIcon size={24} color="#fbbf24" />
              <span className="font-mono" style={{ fontSize: 22, fontWeight: 600, color: '#ffffff' }}>Read Only</span>
            </GlassCard>
          </div>
        </div>
      </div>
    </AbsoluteFill>
  );
};

const SubSpotlight = ({ frame, fps }: BeatProps) => {
  const enter = pop(frame, fps, 0, SPRING.snappy);
  const query = 'src/session.ts'.slice(0, typedLength('src/session.ts', frame, 8, 48));
  const clicked = frame >= 64;
  const pick = pop(frame, fps, 64, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="lilac" />
      <GlassCard radius={30} style={{ width: 1380, transform: `scale(${mix(0.94, 1.0, enter)})` }}>
        <BorderBeam id="spotlight-card" frame={frame} radius={30} colorFrom={BLUE} colorTo={VIOLET} duration={140} opacity={0.75} />
        <div style={{ padding: '32px 40px', display: 'flex', alignItems: 'center', gap: 22, borderBottom: '1px solid rgba(15,23,42,0.08)' }}>
          <SearchIcon size={38} color={BLUE} />
          <span className="font-mono" style={{ fontSize: 42, fontWeight: 600, color: INK }}>
            {query || 'Find across all projects…'}
          </span>
          <span className="font-mono" style={{ marginLeft: 'auto', fontSize: 24, color: MUTED }}>⌘P</span>
        </div>
        <div style={{ padding: '20px 28px', display: 'flex', flexDirection: 'column', gap: 6 }}>
          <div
            style={{
              padding: '22px 26px',
              borderRadius: 18,
              backgroundColor: alpha(BLUE, clicked ? 14 : 6),
              border: `1.5px solid ${alpha(BLUE, clicked ? 44 : 14)}`,
              transform: `scale(${1 - (clicked ? Math.sin(Math.min(1, (frame - 64) / 14) * Math.PI) * 0.015 : 0)})`,
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
            }}
          >
            <span className="font-mono" style={{ fontSize: 32, color: INK, fontWeight: 700 }}>src/session.ts:43</span>
            <span className="font-mono" style={{ fontSize: 22, color: BLUE, fontWeight: 700, opacity: 0.65 + pick * 0.35 }}>
              atlas · jump to line ↵
            </span>
          </div>
          <div style={{ padding: '16px 26px', display: 'flex', justifyContent: 'space-between', color: MUTED, fontSize: 24 }} className="font-mono">
            <span>src/config/navigation.ts</span>
            <span>docs-site</span>
          </div>
          <div style={{ padding: '14px 26px', display: 'flex', justifyContent: 'space-between', color: '#94a3b8', fontSize: 22 }} className="font-mono">
            <span>mac/zshell/Workspace/SearchController.swift</span>
            <span>zshell</span>
          </div>
        </div>
      </GlassCard>

      <OversizedCursor
        frame={frame}
        size={66}
        waypoints={[
          { at: 28, x: 1120, y: 1150 },
          { at: 58, x: 980, y: 540, ease: 'out' },
          { at: 86, x: 980, y: 540 },
          { at: 112, x: 1320, y: 1160, ease: 'in' },
        ]}
        clicks={[64]}
      />
    </AbsoluteFill>
  );
};

const SubPreviewFan = ({ frame, fps }: BeatProps) => {
  const fan = pop(frame, fps, 0, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', perspective: 2200, overflow: 'hidden' }}>
      <SilkCanvas tone="pearl" />
      <div className="font-sans" style={{ position: 'absolute', top: 72, fontSize: 64, fontWeight: 850, letterSpacing: -2, color: INK }}>
        Code. Markdown. Images. <span style={{ color: BLUE }}>Instant.</span>
      </div>

      <div style={{ display: 'flex', gap: 32, marginTop: 74, alignItems: 'center' }}>
        <GlassCard dark radius={26} style={{ width: 530, height: 550, display: 'flex', flexDirection: 'column', transform: `rotateY(${mix(22, 9, fan)}deg) translateX(${(1 - fan) * -60}px)` }}>
          <div style={{ padding: '16px 22px', borderBottom: '1px solid rgba(255,255,255,0.1)', display: 'flex', alignItems: 'center', gap: 8 }}>
            {['#ff5f57', '#febc2e', '#28c840'].map((c) => <span key={c} style={{ width: 10, height: 10, borderRadius: 999, backgroundColor: c }} />)}
            <span className="font-mono" style={{ marginLeft: 10, fontSize: 16, color: '#94a3b8' }}>src/session.ts</span>
          </div>
          <div className="font-mono" style={{ padding: 30, fontSize: 21, lineHeight: 1.9, color: '#e2e8f0' }}>
            <div><span style={{ color: '#64748b' }}>41 </span><span style={{ color: '#c4b5fd' }}>export function</span> reconnect() {'{'}</div>
            <div style={{ backgroundColor: 'rgba(52, 211, 153, 0.14)', borderRadius: 6, padding: '0 6px' }}><span style={{ color: '#64748b' }}>42 </span><span style={{ color: '#34d399' }}>  restoreScrollback();</span></div>
            <div><span style={{ color: '#64748b' }}>43 </span>  attachTerminal();</div>
            <div><span style={{ color: '#64748b' }}>44 </span>  emit(<span style={{ color: '#fde68a' }}>&apos;session.ready&apos;</span>);</div>
            <div><span style={{ color: '#64748b' }}>45 </span>{'}'}</div>
          </div>
        </GlassCard>

        <GlassCard radius={28} style={{ width: 550, height: 590, padding: 36, transform: `scale(${mix(0.92, 1.03, fan)})` }}>
          <div className="font-sans">
            <div style={{ display: 'flex', alignItems: 'center', gap: 20 }}>
              <Img src={icon} style={{ width: 78, height: 78 }} />
              <div>
                <div style={{ fontSize: 34, fontWeight: 800, color: INK }}>README.md</div>
                <div style={{ fontSize: 20, color: BLUE, fontWeight: 600 }}>Live Markdown Preview</div>
              </div>
            </div>
            <div style={{ marginTop: 28, padding: '20px 22px', borderRadius: 16, backgroundColor: 'rgba(241, 245, 251, 0.9)', fontSize: 22, lineHeight: 1.85, color: '#334155' }}>
              • Syntax highlight &amp; line wrap<br />
              • Auto draft recovery<br />
              • Finder drag-and-drop import<br />
              • Split preview beside terminal
            </div>
          </div>
        </GlassCard>

        <GlassCard radius={26} style={{ width: 500, height: 550, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 24, transform: `rotateY(${mix(-22, -9, fan)}deg) translateX(${(1 - fan) * 60}px)` }}>
          <Img src={icon} style={{ width: 220, height: 220, filter: 'drop-shadow(0 18px 34px rgba(15,23,42,0.16))' }} />
          <div style={{ textAlign: 'center' }}>
            <div className="font-sans" style={{ fontSize: 24, fontWeight: 750, color: INK }}>zshell-icon.png</div>
            <div className="font-mono" style={{ marginTop: 6, fontSize: 19, color: TEAL, fontWeight: 700 }}>PNG · HEIC · WebP ≤ 64 MiB</div>
          </div>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};

const SubRemoteUndo = ({ frame, fps }: BeatProps) => {
  const restored = pop(frame, fps, 48, SPRING.snappy);
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="mint" />
      <div style={{ position: 'relative', textAlign: 'center' }}>
        <GlassCard radius={999} style={{ display: 'inline-flex', alignItems: 'center', gap: 14, padding: '12px 26px' }}>
          <FolderIcon size={24} color={GREEN} />
          <span className="font-mono" style={{ fontSize: 22, fontWeight: 700, color: GREEN }}>lab · SSH Remote Editor</span>
        </GlassCard>
        <div className="font-sans" style={{ marginTop: 32, fontSize: 112, fontWeight: 850, letterSpacing: -3.5, color: INK, lineHeight: 1.05 }}>
          Edit remote.<br />
          <span style={{ color: GREEN }}>Undo anything.</span>
        </div>
        <GlassCard
          radius={22}
          style={{
            marginTop: 42,
            display: 'inline-flex',
            alignItems: 'center',
            gap: 14,
            padding: '18px 34px',
            opacity: restored,
            transform: `translateY(${(1 - restored) * 18}px)`,
          }}
        >
          <span style={{ color: GREEN, fontSize: 28, fontWeight: 800 }}>✓</span>
          <span className="font-mono" style={{ fontSize: 26, fontWeight: 650, color: INK }}>Restored from .zshell-trash</span>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};

// Beat 5 (1230–1590f / 6s): 3-Beat Montage stitched with zero-flash OverlapTransition wipes.
export const BeatFilesMontage = ({ frame, fps }: BeatProps) => {
  const OVERLAP = 14;
  if (frame < 120) {
    return <SubSpotlight frame={frame} fps={fps} />;
  }
  if (frame < 240) {
    const local = frame - 120;
    if (local < OVERLAP) {
      return (
        <OverlapTransition
          progress={local / OVERLAP}
          mode="wipe-left"
          outgoing={<SubSpotlight frame={119} fps={fps} />}
          incoming={<SubPreviewFan frame={local} fps={fps} />}
        />
      );
    }
    return <SubPreviewFan frame={local} fps={fps} />;
  }
  const local = frame - 240;
  if (local < OVERLAP) {
    return (
      <OverlapTransition
        progress={local / OVERLAP}
        mode="wipe-left"
        outgoing={<SubPreviewFan frame={119} fps={fps} />}
        incoming={<SubRemoteUndo frame={local} fps={fps} />}
      />
    );
  }
  return <SubRemoteUndo frame={local} fps={fps} />;
};
