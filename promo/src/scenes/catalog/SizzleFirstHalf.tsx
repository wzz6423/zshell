import { AbsoluteFill, Img } from 'remotion';
import icon from '../../../../web/public/zshell-icon.png';
import { GlassCard, SilkCanvas } from '../../components/GlassSurface';
import { FolderIcon, LockIcon, SearchIcon, ShieldIcon } from '../../components/Icons';
import { linear, mix, pop, ramp, SPRING } from '../../lib/motion';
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

// Beat 1 (0–270f / 4.5s): Crisp Apple "Don't Blink" stomp opener — airy pearl white
// with a single Space Black contrast beat, zero tacky glow spam.
export const BeatOpener = ({ frame, fps }: BeatProps) => {
  const words = [
    { from: 0, to: 26, text: 'ONE', dark: false, fg: INK },
    { from: 26, to: 52, text: 'WINDOW.', dark: true, fg: '#ffffff' },
    { from: 52, to: 80, text: 'ZERO', dark: false, fg: INK },
    { from: 80, to: 114, text: 'FRICTION.', dark: false, fg: BLUE },
  ] as const;

  const activeWord = words.find((w) => frame >= w.from && frame < w.to);
  if (activeWord) {
    const local = frame - activeWord.from;
    const slam = pop(local, fps, 0, { damping: 22, mass: 0.65, stiffness: 280 });
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <SilkCanvas tone={activeWord.dark ? 'graphite' : 'pearl'} />
        <div
          className="font-sans"
          style={{
            position: 'relative',
            fontSize: 204,
            fontWeight: 800,
            letterSpacing: -7,
            color: activeWord.fg,
            transform: `scale(${mix(1.16, 1, slam)})`,
            opacity: Math.min(1, slam * 2.5),
          }}
        >
          {activeWord.text}
        </div>
      </AbsoluteFill>
    );
  }

  // 114–270f: Refined bilingual lockup zooms smoothly into the frosted-glass workspace.
  const local = frame - 114;
  const lockIn = pop(local, fps, 0, SPRING.snappy);
  const dive = ramp(local, [104, 156]);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="mist" />
      <div
        style={{
          position: 'relative',
          textAlign: 'center',
          transform: `scale(${mix(0.92, 1, lockIn) * (1 + dive * 3.4)})`,
          opacity: Math.min(1, lockIn * 1.8) * (1 - ramp(local, [124, 156])),
        }}
      >
        <div className="font-sans" style={{ fontSize: 132, fontWeight: 800, letterSpacing: -3.5, color: INK, lineHeight: 1.08 }}>
          终端在中心。
        </div>
        <div className="font-mono" style={{ marginTop: 22, fontSize: 30, letterSpacing: 5, color: BLUE, fontWeight: 600, opacity: linear(local, [14, 34]) }}>
          LOCAL · OPENSSH · NATIVE MACOS
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 2 (270–630f / 6s): "SPLIT" parts smoothly to reveal floating Apple Liquid Glass panes.
export const BeatSplit = ({ frame, fps }: BeatProps) => {
  const crack = pop(frame, fps, 26, { damping: 26, mass: 0.9, stiffness: 145 });
  const hairline = Math.min(ramp(frame, [10, 26]), ramp(frame, [40, 58], [1, 0]));
  const splitDown = pop(frame, fps, 154, SPRING.snappy);
  const sshPulse = pop(frame, fps, 224, SPRING.snappy);
  const keySlam = Math.min(ramp(frame, [20, 26]), ramp(frame, [42, 58], [1, 0]));
  const drift = ramp(frame, [40, 360]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2200 }}>
      <SilkCanvas tone="mist" />

      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          opacity: ramp(frame, [24, 46]),
          transform: `scale(${mix(0.88, 1.01, crack) + drift * 0.03}) rotateX(${mix(12, 3, crack)}deg) rotateY(${mix(-6, 2, drift)}deg)`,
        }}
      >
        <GlassCard radius={28} style={{ width: 1640, height: 820, display: 'flex', flexDirection: 'column' }}>
          {/* Frosted Glass Titlebar */}
          <div style={{ height: 54, padding: '0 24px', borderBottom: '1px solid rgba(15,23,42,0.08)', display: 'flex', alignItems: 'center', gap: 10, backgroundColor: 'rgba(255,255,255,0.45)' }}>
            {['#ff5f57', '#febc2e', '#28c840'].map((c) => (
              <span key={c} style={{ width: 13, height: 13, borderRadius: 999, backgroundColor: c }} />
            ))}
            <span className="font-mono" style={{ marginLeft: 18, fontSize: 18, color: MUTED, fontWeight: 500 }}>
              atlas · feat/reconnect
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

          {/* Translucent Glass Panes */}
          <div style={{ flex: 1, display: 'flex', gap: 16, padding: 20 }}>
            <div
              className="font-mono"
              style={{
                flex: 1.15,
                borderRadius: 18,
                padding: 28,
                backgroundColor: 'rgba(255, 255, 255, 0.72)',
                border: `1.5px solid ${alpha(BLUE, 34)}`,
                boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.9), 0 10px 30px rgba(15,23,42,0.05)',
                fontSize: 25,
                lineHeight: 1.75,
                color: INK,
              }}
            >
              <div style={{ color: MUTED, fontSize: 18, marginBottom: 14 }}>~/src/atlas <span style={{ color: VIOLET, fontWeight: 600 }}>feat/reconnect</span></div>
              <div><span style={{ color: BLUE, fontWeight: 700 }}>›</span> bun run dev</div>
              <div style={{ color: GREEN, marginTop: 6, fontWeight: 600 }}>VITE v6 ready in 142 ms</div>
              <div style={{ color: MUTED, marginTop: 6 }}>Local: <span style={{ color: BLUE }}>http://localhost:3000</span></div>
              <div style={{ marginTop: 28, display: 'flex', gap: 12 }}>
                <span style={{ padding: '7px 14px', borderRadius: 10, fontSize: 16, fontWeight: 600, backgroundColor: alpha(BLUE, 10), color: BLUE }}>⌘P Command Palette</span>
                <span style={{ padding: '7px 14px', borderRadius: 10, fontSize: 16, fontWeight: 600, backgroundColor: alpha(VIOLET, 10), color: VIOLET }}>⌘O Workspace Templates</span>
              </div>
            </div>

            <div style={{ flex: 1, display: 'flex', flexDirection: 'column', gap: 16 }}>
              <div
                className="font-mono"
                style={{
                  flex: 1,
                  borderRadius: 18,
                  padding: 26,
                  backgroundColor: 'rgba(255, 255, 255, 0.68)',
                  border: '1px solid rgba(15,23,42,0.08)',
                  boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.9)',
                  fontSize: 23,
                  lineHeight: 1.7,
                  color: INK,
                }}
              >
                <div style={{ fontSize: 16, color: MUTED, marginBottom: 10 }}>tests · split right (⌘D)</div>
                <div><span style={{ color: BLUE, fontWeight: 700 }}>›</span> bun test</div>
                <div style={{ color: GREEN, fontWeight: 700, marginTop: 8 }}>✓ 37 pass · 0 fail · 1.28 s</div>
              </div>

              {splitDown > 0.01 ? (
                <div
                  className="font-mono"
                  style={{
                    flex: splitDown,
                    borderRadius: 18,
                    padding: 24,
                    backgroundColor: 'rgba(255, 255, 255, 0.68)',
                    border: `1px solid ${alpha(VIOLET, 26)}`,
                    boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.9)',
                    fontSize: 21,
                    lineHeight: 1.65,
                    color: INK,
                    opacity: Math.min(1, splitDown * 1.5),
                    overflow: 'hidden',
                  }}
                >
                  <div style={{ fontSize: 16, color: VIOLET, fontWeight: 600, marginBottom: 8 }}>devbox · OpenSSH (⌘⇧D)</div>
                  <div style={{ color: MUTED }}>[ssh] Host devbox resolved from ~/.ssh/config</div>
                  <div style={{ color: GREEN, fontWeight: 600 }}>[ready] Remote workspace attached</div>
                </div>
              ) : null}
            </div>
          </div>
        </GlassCard>
      </AbsoluteFill>

      {/* Clean architectural "SPLIT" panels slide apart smoothly */}
      {crack < 0.995 ? (
        <>
          <AbsoluteFill
            style={{
              backgroundColor: '#f5f6fa',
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
              backgroundColor: '#f5f6fa',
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

      {/* Minimal razor hairline instead of tacky neon laser */}
      {hairline > 0.01 ? (
        <div
          style={{
            position: 'absolute',
            left: '50%',
            top: '14%',
            bottom: '14%',
            width: 2,
            marginLeft: -1,
            backgroundColor: BLUE,
            opacity: hairline * 0.75,
          }}
        />
      ) : null}

      {keySlam > 0.01 ? (
        <GlassCard
          radius={18}
          style={{
            position: 'absolute',
            right: 92,
            bottom: 72,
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

// Beat 3 (630–930f / 5s): Crisp Frosted-Glass Macro Close-Up — zsh completion & Keyboard Hints.
export const BeatHints = ({ frame, fps }: BeatProps) => {
  const enter = pop(frame, fps, 0, SPRING.snappy);
  const typed = 'git ch'.slice(0, typedLength('git ch', frame, 12, 46));
  const accepted = frame >= 82;
  const tabSlam = Math.min(ramp(frame, [48, 56]), ramp(frame, [74, 88], [1, 0]));
  const hintsOn = pop(frame, fps, 118, SPRING.bouncy);
  const pickedS = pop(frame, fps, 186, SPRING.snappy);
  const pan = ramp(frame, [0, 300]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2000 }}>
      <SilkCanvas tone="pearl" />

      <div
        className="font-sans"
        style={{
          position: 'absolute',
          left: -40,
          top: -50,
          fontSize: 320,
          fontWeight: 900,
          letterSpacing: -14,
          color: 'rgba(15, 23, 42, 0.035)',
          whiteSpace: 'nowrap',
          transform: `translateX(${-pan * 110}px)`,
        }}
      >
        KEYBOARD FIRST
      </div>

      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          transform: `scale(${mix(0.95, 1.04, pan)}) rotateX(${mix(8, 4, pan)}deg) rotateY(${mix(6, -3, pan)}deg)`,
          opacity: Math.min(1, enter * 1.6),
        }}
      >
        <GlassCard radius={34} style={{ width: 1580, padding: '62px 74px' }}>
          <div className="font-mono" style={{ fontSize: 42, lineHeight: 1.75, color: INK }}>
            <div style={{ fontSize: 22, color: MUTED, marginBottom: 24, display: 'flex', justifyContent: 'space-between' }}>
              <span>~/src/atlas <span style={{ color: VIOLET, fontWeight: 700 }}>{accepted ? 'feat/reconnect' : 'main'}</span></span>
              <span style={{ color: BLUE, fontWeight: 700 }}>ZSH COMPLETION · ⌘⇧H HINTS</span>
            </div>

            <div style={{ fontWeight: 600 }}>
              <span style={{ color: BLUE }}>› </span>
              {accepted ? 'git checkout feat/reconnect' : typed}
              {!accepted ? <span style={{ color: '#cbd5e1' }}>eckout feat/reconnect</span> : null}
              <span
                style={{
                  display: 'inline-block',
                  width: 5,
                  height: 46,
                  marginLeft: 4,
                  verticalAlign: 'text-bottom',
                  backgroundColor: BLUE,
                  opacity: cursorOpacity(frame, frame < 46),
                }}
              />
            </div>

            <div style={{ marginTop: 36, paddingTop: 32, borderTop: '1.5px solid rgba(15,23,42,0.08)', fontSize: 38 }}>
              <div style={{ display: 'flex', alignItems: 'center', gap: 16 }}>
                <span style={{ color: MUTED }}>Local:</span>
                <span style={{ color: BLUE, textDecoration: 'underline', textUnderlineOffset: 6 }}>http://localhost:3000</span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 28, fontWeight: 800, backgroundColor: '#fef3c7', color: AMBER, border: `1.5px solid ${alpha(AMBER, 45)}`, opacity: hintsOn, transform: `scale(${0.6 + hintsOn * 0.4})` }}>A</span>
              </div>

              <div style={{ marginTop: 18, display: 'flex', alignItems: 'center', gap: 16 }}>
                <span style={{ padding: '2px 12px', borderRadius: 10, backgroundColor: alpha(AMBER, pickedS * 18), fontWeight: 700 }}>
                  src/session.ts:43:7
                </span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 28, fontWeight: 800, backgroundColor: pickedS > 0.4 ? INK : '#fef3c7', color: pickedS > 0.4 ? '#ffffff' : AMBER, border: `1.5px solid ${pickedS > 0.4 ? INK : alpha(AMBER, 45)}`, opacity: hintsOn, transform: `scale(${(0.6 + hintsOn * 0.4) * (1 + pickedS * 0.12)})` }}>S</span>
                <span style={{ marginLeft: 18, color: MUTED }}>7c48a91</span>
                <span style={{ padding: '4px 16px', borderRadius: 10, fontSize: 28, fontWeight: 800, backgroundColor: '#fef3c7', color: AMBER, border: `1.5px solid ${alpha(AMBER, 45)}`, opacity: hintsOn, transform: `scale(${0.6 + hintsOn * 0.4})` }}>F</span>
              </div>
            </div>

            <div
              className="font-sans"
              style={{
                marginTop: 34,
                display: 'inline-flex',
                alignItems: 'center',
                gap: 14,
                padding: '12px 26px',
                borderRadius: 999,
                fontSize: 25,
                fontWeight: 700,
                backgroundColor: INK,
                color: '#ffffff',
                opacity: pickedS,
                transform: `translateY(${(1 - pickedS) * 14}px)`,
              }}
            >
              <span style={{ color: '#34d399' }}>✓</span> Copied src/session.ts:43:7 · ⌘⌥H opens directly
            </div>
          </div>
        </GlassCard>
      </AbsoluteFill>

      {tabSlam > 0.01 ? (
        <GlassCard radius={18} style={{ position: 'absolute', right: 120, top: 110, padding: '16px 34px', opacity: tabSlam, transform: `scale(${0.88 + tabSlam * 0.12})` }}>
          <span className="font-mono" style={{ fontSize: 30, fontWeight: 800, color: INK }}>Tab ⇥</span>
        </GlassCard>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 4 (930–1230f / 5s): Restrained Space Black Contrast Beat — Local Secret Redaction.
export const BeatRedact = ({ frame, fps }: BeatProps) => {
  const sweep = ramp(frame, [52, 138]);
  const redacted = frame >= 98;
  const stamp = pop(frame, fps, 144, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="graphite" />

      <div style={{ width: 1660, position: 'relative' }}>
        <GlassCard dark radius={30} style={{ padding: '54px 62px' }}>
          {/* Clean, refined glass refraction line sweeping across */}
          {sweep > 0.01 && sweep < 0.99 ? (
            <div
              style={{
                position: 'absolute',
                top: 0,
                bottom: 0,
                left: `${sweep * 100}%`,
                width: 2,
                backgroundColor: 'rgba(255,255,255,0.85)',
                boxShadow: '0 0 24px rgba(255,255,255,0.45)',
                zIndex: 5,
              }}
            />
          ) : null}

          <div className="font-mono" style={{ fontSize: 39, lineHeight: 1.85, color: '#f1f5f9' }}>
            <div>
              <span style={{ color: '#94a3b8' }}>› </span>curl -H &quot;Authorization:{' '}
              {redacted ? (
                <span style={{ backgroundColor: '#ffffff', color: INK, fontWeight: 800, padding: '4px 18px', borderRadius: 10 }}>
                  [REDACTED]
                </span>
              ) : (
                <span style={{ color: '#fca5a5' }}>Bearer eyJhbGciOiJIUzI1NiJ9…</span>
              )}
              &quot;
            </div>
            <div style={{ marginTop: 10, color: '#94a3b8' }}>
              HTTP/2 200 · token=
              {redacted ? (
                <span style={{ backgroundColor: '#ffffff', color: INK, fontWeight: 800, padding: '4px 18px', borderRadius: 10 }}>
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
            transform: `translateY(${(1 - stamp) * 28}px)`,
          }}
        >
          <div>
            <div className="font-sans" style={{ fontSize: 92, fontWeight: 800, letterSpacing: -3, color: '#ffffff', lineHeight: 1 }}>
              Share safely.
            </div>
            <div className="font-sans" style={{ marginTop: 14, fontSize: 30, color: '#94a3b8' }}>
              本地自动脱敏 · 会话书签 · 面板只读锁定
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

// Beat 5 (1230–1590f / 6s): 3-Beat Bright Apple Liquid Glass Montage — Spotlight, 3D Previews, SSH Trash.
export const BeatFilesMontage = ({ frame, fps }: BeatProps) => {
  if (frame < 120) {
    const enter = pop(frame, fps, 0, SPRING.snappy);
    const query = 'src/session.ts'.slice(0, typedLength('src/session.ts', frame, 8, 52));
    const pick = pop(frame, fps, 62, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <SilkCanvas tone="lilac" />
        <GlassCard radius={30} style={{ width: 1360, transform: `scale(${mix(0.93, 1.02, enter)})` }}>
          <div style={{ padding: '32px 40px', display: 'flex', alignItems: 'center', gap: 22, borderBottom: '1px solid rgba(15,23,42,0.08)' }}>
            <SearchIcon size={38} color={BLUE} />
            <span className="font-mono" style={{ fontSize: 42, fontWeight: 600, color: INK }}>
              {query || 'Find across all projects…'}
            </span>
            <span className="font-mono" style={{ marginLeft: 'auto', fontSize: 24, color: MUTED }}>⌘P</span>
          </div>
          <div style={{ padding: '20px 28px' }}>
            <div
              style={{
                padding: '22px 26px',
                borderRadius: 18,
                backgroundColor: alpha(BLUE, 10 * pick),
                border: `1px solid ${alpha(BLUE, 28 * pick)}`,
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'space-between',
              }}
            >
              <span className="font-mono" style={{ fontSize: 32, color: INK, fontWeight: 700 }}>src/session.ts:43</span>
              <span className="font-mono" style={{ fontSize: 22, color: BLUE, fontWeight: 600 }}>atlas · jump to line</span>
            </div>
            <div style={{ padding: '18px 26px', display: 'flex', justifyContent: 'space-between', color: MUTED, fontSize: 25 }} className="font-mono">
              <span>src/config/navigation.ts</span>
              <span>docs-site</span>
            </div>
          </div>
        </GlassCard>
      </AbsoluteFill>
    );
  }

  if (frame < 240) {
    const local = frame - 120;
    const fan = pop(local, fps, 0, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', perspective: 2200 }}>
        <SilkCanvas tone="pearl" />
        <div className="font-sans" style={{ position: 'absolute', top: 76, fontSize: 64, fontWeight: 800, letterSpacing: -2, color: INK }}>
          Code. Markdown. Images. <span style={{ color: BLUE }}>Instant.</span>
        </div>

        <div style={{ display: 'flex', gap: 32, marginTop: 70, alignItems: 'center' }}>
          <GlassCard dark radius={26} style={{ width: 520, height: 540, padding: 34, transform: `rotateY(${mix(24, 10, fan)}deg) translateX(${(1 - fan) * -80}px)` }}>
            <div className="font-mono" style={{ fontSize: 22, lineHeight: 1.85, color: '#e2e8f0' }}>
              <div style={{ color: '#94a3b8', fontSize: 18, marginBottom: 18 }}>src/session.ts</div>
              <div><span style={{ color: '#c4b5fd' }}>export function</span> reconnect() {'{'}</div>
              <div style={{ color: '#34d399' }}>  restoreScrollback();</div>
              <div>  attachTerminal();</div>
              <div>{'}'}</div>
            </div>
          </GlassCard>

          <GlassCard radius={28} style={{ width: 540, height: 580, padding: 36, transform: `scale(${mix(0.9, 1.03, fan)})` }}>
            <div className="font-sans">
              <div style={{ display: 'flex', alignItems: 'center', gap: 20 }}>
                <Img src={icon} style={{ width: 78, height: 78 }} />
                <div>
                  <div style={{ fontSize: 34, fontWeight: 800, color: INK }}>README.md</div>
                  <div style={{ fontSize: 20, color: MUTED }}>Live Markdown Preview</div>
                </div>
              </div>
              <div style={{ marginTop: 32, fontSize: 24, lineHeight: 1.8, color: '#334155' }}>
                • Syntax highlight &amp; line wrap<br />
                • Auto draft recovery<br />
                • Finder drag-and-drop import
              </div>
            </div>
          </GlassCard>

          <GlassCard radius={26} style={{ width: 500, height: 540, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 24, transform: `rotateY(${mix(-24, -10, fan)}deg) translateX(${(1 - fan) * 80}px)` }}>
            <Img src={icon} style={{ width: 230, height: 230 }} />
            <span className="font-mono" style={{ fontSize: 20, color: TEAL, fontWeight: 700 }}>PNG · HEIC · WebP ≤ 64 MiB</span>
          </GlassCard>
        </div>
      </AbsoluteFill>
    );
  }

  const local = frame - 240;
  const popIn = pop(local, fps, 0, SPRING.snappy);
  const restored = pop(local, fps, 48, SPRING.snappy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <SilkCanvas tone="mint" />
      <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(0.93, 1, popIn)})` }}>
        <GlassCard radius={999} style={{ display: 'inline-flex', alignItems: 'center', gap: 14, padding: '12px 26px' }}>
          <FolderIcon size={24} color={GREEN} />
          <span className="font-mono" style={{ fontSize: 22, fontWeight: 600, color: GREEN }}>lab · SSH Remote Editor</span>
        </GlassCard>
        <div className="font-sans" style={{ marginTop: 32, fontSize: 112, fontWeight: 850, letterSpacing: -3.5, color: INK, lineHeight: 1.05 }}>
          Edit remote.<br />
          <span style={{ color: GREEN }}>Undo anything.</span>
        </div>
        <GlassCard
          radius={20}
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
          <span className="font-mono" style={{ fontSize: 26, fontWeight: 600, color: INK }}>Restored from .zshell-trash</span>
        </GlassCard>
      </div>
    </AbsoluteFill>
  );
};
