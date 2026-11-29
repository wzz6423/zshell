import { AbsoluteFill, Img } from 'remotion';
import icon from '../../../../web/public/zshell-icon.png';
import { FolderIcon, LockIcon, SearchIcon, ShieldIcon } from '../../components/Icons';
import { AnamorphicFlare, AuroraField, SpecularSweep } from '../../components/StudioLights';
import { linear, mix, pop, ramp, SPRING } from '../../lib/motion';
import { cursorOpacity, typedLength } from '../../lib/typing';
import { alpha } from '../../theme';

type BeatProps = { frame: number; fps: number };

const DARK = '#05070e';
const DARK_CARD = 'rgba(12, 18, 32, 0.88)';
const DARK_LINE = 'rgba(255,255,255,0.12)';
const LIGHT = '#f8fafc';
const CYAN = '#22d3ee';
const BLUE = '#4f8bff';
const VIOLET = '#a78bfa';
const GREEN = '#34d399';
const AMBER = '#fbbf24';
const RED = '#fb7185';
const PINK = '#f472b6';

// Beat 1 (0–270f / 4.5s): "Don't Blink" stomp opener with living aurora + anamorphic flare.
export const BeatOpener = ({ frame, fps }: BeatProps) => {
  const words = [
    { from: 0, to: 26, text: 'ONE', dark: true, fg: '#ffffff', flare: BLUE },
    { from: 26, to: 52, text: 'WINDOW.', dark: false, fg: DARK, flare: CYAN },
    { from: 52, to: 80, text: 'ZERO', dark: true, fg: '#ffffff', flare: VIOLET },
    { from: 80, to: 114, text: 'FRICTION.', dark: true, fg: CYAN, flare: CYAN },
  ] as const;

  const activeWord = words.find((w) => frame >= w.from && frame < w.to);
  if (activeWord) {
    const local = frame - activeWord.from;
    const slam = pop(local, fps, 0, { damping: 20, mass: 0.65, stiffness: 280 });
    return (
      <AbsoluteFill style={{ backgroundColor: activeWord.dark ? DARK : '#ffffff', alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        {activeWord.dark ? (
          <>
            <AuroraField frame={frame * 2} fps={fps} palette={[activeWord.flare, BLUE, VIOLET]} intensity={1.35} showGrid={false} />
            <AnamorphicFlare color={activeWord.flare} top="50%" opacity={0.85} width={1750} scaleX={0.8 + slam * 0.25} />
          </>
        ) : null}
        <div
          className="font-sans"
          style={{
            position: 'relative',
            fontSize: 210,
            fontWeight: 800,
            letterSpacing: -7,
            color: activeWord.fg,
            textShadow: activeWord.dark ? `0 0 80px ${alpha(activeWord.flare, 45)}` : undefined,
            transform: `scale(${mix(1.22, 1, slam)})`,
            opacity: Math.min(1, slam * 2.5),
          }}
        >
          {activeWord.text}
        </div>
      </AbsoluteFill>
    );
  }

  // 114–270f: Bilingual lockup zooms straight through into Beat 2 with luminous aura.
  const local = frame - 114;
  const lockIn = pop(local, fps, 0, SPRING.snappy);
  const dive = ramp(local, [104, 156]);
  const glow = ramp(local, [8, 72]);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <AuroraField frame={frame} fps={fps} palette={[CYAN, BLUE, PINK]} intensity={1.25} />
      <AnamorphicFlare color={CYAN} top="48%" opacity={glow * (1 - dive * 0.8)} width={1800} scaleX={0.7 + glow * 0.4} />
      <div
        style={{
          position: 'relative',
          textAlign: 'center',
          transform: `scale(${mix(0.9, 1, lockIn) * (1 + dive * 3.8)})`,
          opacity: Math.min(1, lockIn * 1.8) * (1 - ramp(local, [124, 156])),
        }}
      >
        <div
          className="font-sans"
          style={{
            fontSize: 136,
            fontWeight: 850,
            letterSpacing: -3,
            color: '#ffffff',
            lineHeight: 1.08,
            textShadow: `0 0 90px ${alpha(CYAN, 40)}`,
          }}
        >
          终端在中心。
        </div>
        <div className="font-mono" style={{ marginTop: 24, fontSize: 34, letterSpacing: 6, color: CYAN, opacity: linear(local, [14, 34]) }}>
          LOCAL · OPENSSH · NATIVE MACOS
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 2 (270–630f / 6s): "SPLIT" cracks apart with volumetric aurora + glass specular sweep.
export const BeatSplit = ({ frame, fps }: BeatProps) => {
  const crack = pop(frame, fps, 28, { damping: 24, mass: 0.9, stiffness: 150 });
  const laser = Math.min(ramp(frame, [10, 28]), ramp(frame, [42, 62], [1, 0]));
  const splitDown = pop(frame, fps, 154, SPRING.snappy);
  const sshPulse = pop(frame, fps, 224, SPRING.snappy);
  const keySlam = Math.min(ramp(frame, [20, 26]), ramp(frame, [40, 56], [1, 0]));
  const drift = ramp(frame, [40, 360]);

  return (
    <AbsoluteFill style={{ overflow: 'hidden', perspective: 2200 }}>
      <AuroraField frame={frame + 300} fps={fps} palette={[CYAN, BLUE, VIOLET]} intensity={1.2} />

      {/* Live 3D-angled frosted dark-glass Zshell workspace */}
      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          opacity: ramp(frame, [26, 48]),
          transform: `scale(${mix(0.84, 1.02, crack) + drift * 0.04}) rotateX(${mix(16, 4, crack)}deg) rotateY(${mix(-9, 3, drift)}deg)`,
        }}
      >
        <div
          style={{
            width: 1640,
            height: 820,
            borderRadius: 24,
            backgroundColor: DARK_CARD,
            border: `1.5px solid ${alpha(CYAN, 46)}`,
            boxShadow: `inset 0 1px 0 rgba(255,255,255,0.22), 0 50px 140px rgba(0,0,0,0.75), 0 0 110px ${alpha(CYAN, 24)}`,
            overflow: 'hidden',
            display: 'flex',
            flexDirection: 'column',
            position: 'relative',
          }}
        >
          <SpecularSweep progress={ramp(frame, [40, 220])} opacity={0.14} />

          {/* Window Chrome */}
          <div style={{ height: 54, padding: '0 24px', borderBottom: `1px solid ${DARK_LINE}`, display: 'flex', alignItems: 'center', gap: 10, backgroundColor: 'rgba(255,255,255,0.03)' }}>
            {['#ff5f57', '#febc2e', '#28c840'].map((c) => (
              <span key={c} style={{ width: 13, height: 13, borderRadius: 999, backgroundColor: c }} />
            ))}
            <span className="font-mono" style={{ marginLeft: 18, fontSize: 18, color: '#94a3b8' }}>
              atlas · feat/reconnect
            </span>
            <span
              className="font-mono"
              style={{
                marginLeft: 'auto',
                padding: '5px 14px',
                borderRadius: 999,
                fontSize: 15,
                color: GREEN,
                backgroundColor: alpha(GREEN, 16),
                border: `1px solid ${alpha(GREEN, 48)}`,
                boxShadow: `0 0 24px ${alpha(GREEN, 28)}`,
                opacity: sshPulse,
                transform: `scale(${0.85 + sshPulse * 0.15})`,
              }}
            >
              ● devbox · ~/.ssh/config connected
            </span>
          </div>

          {/* Panes */}
          <div style={{ flex: 1, display: 'flex', gap: 14, padding: 18 }}>
            <div
              className="font-mono"
              style={{
                flex: 1.15,
                borderRadius: 16,
                padding: 28,
                backgroundColor: 'rgba(6, 10, 20, 0.85)',
                border: `1.5px solid ${alpha(CYAN, 52)}`,
                boxShadow: `inset 0 1px 0 rgba(255,255,255,0.12)`,
                fontSize: 25,
                lineHeight: 1.75,
                color: '#e2e8f0',
              }}
            >
              <div style={{ color: '#64748b', fontSize: 18, marginBottom: 14 }}>~/src/atlas <span style={{ color: VIOLET }}>feat/reconnect</span></div>
              <div><span style={{ color: CYAN }}>›</span> bun run dev</div>
              <div style={{ color: GREEN, marginTop: 6 }}>VITE v6 ready in 142 ms</div>
              <div style={{ color: '#94a3b8', marginTop: 6 }}>Local: <span style={{ color: CYAN }}>http://localhost:3000</span></div>
              <div style={{ marginTop: 26, display: 'flex', gap: 12 }}>
                <span style={{ padding: '6px 14px', borderRadius: 8, fontSize: 16, backgroundColor: alpha(CYAN, 16), color: CYAN, border: `1px solid ${alpha(CYAN, 35)}` }}>⌘P Command Palette</span>
                <span style={{ padding: '6px 14px', borderRadius: 8, fontSize: 16, backgroundColor: alpha(VIOLET, 16), color: VIOLET, border: `1px solid ${alpha(VIOLET, 35)}` }}>⌘O Workspace Templates</span>
              </div>
            </div>

            <div style={{ flex: 1, display: 'flex', flexDirection: 'column', gap: 14 }}>
              <div
                className="font-mono"
                style={{
                  flex: 1,
                  borderRadius: 16,
                  padding: 26,
                  backgroundColor: 'rgba(6, 10, 20, 0.85)',
                  border: `1px solid ${DARK_LINE}`,
                  fontSize: 23,
                  lineHeight: 1.7,
                  color: '#e2e8f0',
                }}
              >
                <div style={{ fontSize: 16, color: '#64748b', marginBottom: 10 }}>tests · split right (⌘D)</div>
                <div><span style={{ color: CYAN }}>›</span> bun test</div>
                <div style={{ color: GREEN, fontWeight: 700, marginTop: 8 }}>✓ 37 pass · 0 fail · 1.28 s</div>
              </div>

              {splitDown > 0.01 ? (
                <div
                  className="font-mono"
                  style={{
                    flex: splitDown,
                    borderRadius: 16,
                    padding: 24,
                    backgroundColor: 'rgba(6, 10, 20, 0.85)',
                    border: `1px solid ${alpha(VIOLET, 52)}`,
                    boxShadow: `0 0 36px ${alpha(VIOLET, 18)}`,
                    fontSize: 21,
                    lineHeight: 1.65,
                    color: '#cbd5e1',
                    opacity: Math.min(1, splitDown * 1.5),
                    overflow: 'hidden',
                  }}
                >
                  <div style={{ fontSize: 16, color: VIOLET, marginBottom: 8 }}>devbox · OpenSSH (⌘⇧D)</div>
                  <div>[ssh] Host devbox resolved from ~/.ssh/config</div>
                  <div style={{ color: GREEN }}>[ready] Remote workspace attached</div>
                </div>
              ) : null}
            </div>
          </div>
        </div>
      </AbsoluteFill>

      {/* The giant word "SPLIT" physically tears in half left & right */}
      {crack < 0.995 ? (
        <>
          <AbsoluteFill
            style={{
              backgroundColor: DARK,
              clipPath: 'inset(0 50% 0 0)',
              transform: `translateX(${-crack * 1020}px)`,
              alignItems: 'center',
              justifyContent: 'center',
            }}
          >
            <AuroraField frame={frame} fps={fps} palette={[CYAN, BLUE, VIOLET]} intensity={1.1} showGrid={false} />
            <div className="font-sans" style={{ position: 'relative', fontSize: 240, fontWeight: 900, letterSpacing: -8, color: '#ffffff' }}>SPLIT</div>
          </AbsoluteFill>
          <AbsoluteFill
            style={{
              backgroundColor: DARK,
              clipPath: 'inset(0 0 0 50%)',
              transform: `translateX(${crack * 1020}px)`,
              alignItems: 'center',
              justifyContent: 'center',
            }}
          >
            <AuroraField frame={frame} fps={fps} palette={[CYAN, BLUE, VIOLET]} intensity={1.1} showGrid={false} />
            <div className="font-sans" style={{ position: 'relative', fontSize: 240, fontWeight: 900, letterSpacing: -8, color: '#ffffff' }}>SPLIT</div>
          </AbsoluteFill>
        </>
      ) : null}

      {/* Razor-sharp cyan laser slice down the center */}
      {laser > 0.01 ? (
        <div
          style={{
            position: 'absolute',
            left: '50%',
            top: 0,
            bottom: 0,
            width: 5,
            marginLeft: -2.5,
            backgroundColor: '#ffffff',
            boxShadow: `0 0 46px 14px ${alpha(CYAN, 85)}`,
            opacity: laser,
          }}
        />
      ) : null}

      {keySlam > 0.01 ? (
        <div
          className="font-mono"
          style={{
            position: 'absolute',
            right: 90,
            bottom: 72,
            padding: '16px 32px',
            borderRadius: 18,
            fontSize: 34,
            fontWeight: 800,
            color: DARK,
            backgroundColor: CYAN,
            boxShadow: `0 0 70px ${alpha(CYAN, 85)}`,
            opacity: keySlam,
            transform: `scale(${0.86 + keySlam * 0.14})`,
          }}
        >
          ⌘ D
        </div>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 3 (630–930f / 5s): Crisp White Contrast Flip — 2.2x macro terminal with studio rim light.
export const BeatHints = ({ frame, fps }: BeatProps) => {
  const enter = pop(frame, fps, 0, SPRING.snappy);
  const typed = 'git ch'.slice(0, typedLength('git ch', frame, 12, 46));
  const accepted = frame >= 82;
  const tabSlam = Math.min(ramp(frame, [48, 56]), ramp(frame, [74, 88], [1, 0]));
  const hintsOn = pop(frame, fps, 118, SPRING.bouncy);
  const pickedS = pop(frame, fps, 186, SPRING.snappy);
  const pan = ramp(frame, [0, 300]);

  return (
    <AbsoluteFill
      style={{
        backgroundColor: LIGHT,
        backgroundImage: 'radial-gradient(ellipse 80% 60% at 20% 10%, rgba(56,189,248,0.16), transparent 60%), radial-gradient(ellipse 70% 60% at 85% 90%, rgba(167,139,250,0.16), transparent 60%)',
        overflow: 'hidden',
        perspective: 2000,
      }}
    >
      <div
        className="font-sans"
        style={{
          position: 'absolute',
          left: -40,
          top: -60,
          fontSize: 340,
          fontWeight: 900,
          letterSpacing: -14,
          color: 'rgba(15, 23, 42, 0.045)',
          whiteSpace: 'nowrap',
          transform: `translateX(${-pan * 120}px)`,
        }}
      >
        KEYBOARD FIRST
      </div>

      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          transform: `scale(${mix(0.95, 1.05, pan)}) rotateX(${mix(10, 5, pan)}deg) rotateY(${mix(7, -4, pan)}deg)`,
          opacity: Math.min(1, enter * 1.6),
        }}
      >
        <div
          className="font-mono"
          style={{
            width: 1580,
            padding: '62px 74px',
            borderRadius: 32,
            backgroundColor: '#ffffff',
            border: '1.5px solid rgba(15,23,42,0.1)',
            boxShadow: '0 50px 140px rgba(15,23,42,0.15)',
            fontSize: 42,
            lineHeight: 1.75,
            color: '#0f172a',
            position: 'relative',
            overflow: 'hidden',
          }}
        >
          <SpecularSweep progress={ramp(frame, [20, 260])} opacity={0.35} />
          <div style={{ fontSize: 22, color: '#64748b', marginBottom: 24, display: 'flex', justifyContent: 'space-between' }}>
            <span>~/src/atlas <span style={{ color: '#7c3aed', fontWeight: 700 }}>{accepted ? 'feat/reconnect' : 'main'}</span></span>
            <span style={{ color: '#0284c7', fontWeight: 700 }}>ZSH COMPLETION · ⌘⇧H HINTS</span>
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

          <div style={{ marginTop: 36, paddingTop: 32, borderTop: '2px solid #f1f5f9', fontSize: 38 }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: 16 }}>
              <span style={{ color: '#64748b' }}>Local:</span>
              <span style={{ color: '#0284c7', textDecoration: 'underline', textUnderlineOffset: 6 }}>http://localhost:3000</span>
              <span
                style={{
                  padding: '4px 16px',
                  borderRadius: 10,
                  fontSize: 28,
                  fontWeight: 800,
                  backgroundColor: AMBER,
                  color: '#0f172a',
                  boxShadow: `0 8px 26px ${alpha(AMBER, 55)}`,
                  opacity: hintsOn,
                  transform: `scale(${0.6 + hintsOn * 0.4})`,
                }}
              >
                A
              </span>
            </div>

            <div style={{ marginTop: 18, display: 'flex', alignItems: 'center', gap: 16 }}>
              <span style={{ padding: '2px 12px', borderRadius: 10, backgroundColor: alpha(AMBER, pickedS * 34), fontWeight: 700 }}>
                src/session.ts:43:7
              </span>
              <span
                style={{
                  padding: '4px 16px',
                  borderRadius: 10,
                  fontSize: 28,
                  fontWeight: 800,
                  backgroundColor: pickedS > 0.4 ? '#0f172a' : AMBER,
                  color: pickedS > 0.4 ? AMBER : '#0f172a',
                  boxShadow: `0 8px 30px ${alpha(AMBER, 65)}`,
                  opacity: hintsOn,
                  transform: `scale(${(0.6 + hintsOn * 0.4) * (1 + pickedS * 0.14)})`,
                }}
              >
                S
              </span>
              <span style={{ marginLeft: 18, color: '#64748b' }}>7c48a91</span>
              <span
                style={{
                  padding: '4px 16px',
                  borderRadius: 10,
                  fontSize: 28,
                  fontWeight: 800,
                  backgroundColor: AMBER,
                  color: '#0f172a',
                  opacity: hintsOn,
                  transform: `scale(${0.6 + hintsOn * 0.4})`,
                }}
              >
                F
              </span>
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
              fontSize: 26,
              fontWeight: 700,
              backgroundColor: '#0f172a',
              color: '#ffffff',
              opacity: pickedS,
              transform: `translateY(${(1 - pickedS) * 16}px)`,
            }}
          >
            <span style={{ color: GREEN }}>✓</span> Copied src/session.ts:43:7 · ⌘⌥H opens directly
          </div>
        </div>
      </AbsoluteFill>

      {tabSlam > 0.01 ? (
        <div
          className="font-mono"
          style={{
            position: 'absolute',
            right: 120,
            top: 110,
            padding: '16px 34px',
            borderRadius: 18,
            fontSize: 32,
            fontWeight: 800,
            backgroundColor: '#0f172a',
            color: '#ffffff',
            boxShadow: '0 24px 60px rgba(15,23,42,0.28)',
            opacity: tabSlam,
            transform: `scale(${0.85 + tabSlam * 0.15})`,
          }}
        >
          Tab ⇥
        </div>
      ) : null}
    </AbsoluteFill>
  );
};

// Beat 4 (930–1230f / 5s): "REDACT" Censor Bar Slam — volumetric red-to-emerald studio shift.
export const BeatRedact = ({ frame, fps }: BeatProps) => {
  const sweep = ramp(frame, [52, 138]);
  const redacted = frame >= 98;
  const stamp = pop(frame, fps, 144, SPRING.bouncy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <AuroraField
        frame={frame + 600}
        fps={fps}
        palette={redacted ? [GREEN, CYAN, BLUE] : [RED, AMBER, VIOLET]}
        intensity={1.3}
      />
      <AnamorphicFlare color={redacted ? GREEN : RED} top="40%" opacity={0.7} width={1700} />

      <div style={{ width: 1680, position: 'relative' }}>
        <div
          className="font-mono"
          style={{
            padding: '54px 62px',
            borderRadius: 28,
            backgroundColor: DARK_CARD,
            border: `2px solid ${alpha(redacted ? GREEN : RED, 58)}`,
            boxShadow: `inset 0 1px 0 rgba(255,255,255,0.2), 0 40px 120px rgba(0,0,0,0.72), 0 0 90px ${alpha(redacted ? GREEN : RED, 28)}`,
            fontSize: 40,
            lineHeight: 1.85,
            color: '#e2e8f0',
            position: 'relative',
            overflow: 'hidden',
          }}
        >
          {sweep > 0.01 && sweep < 0.99 ? (
            <div
              style={{
                position: 'absolute',
                top: 0,
                bottom: 0,
                left: `${sweep * 100}%`,
                width: 6,
                backgroundColor: '#ffffff',
                boxShadow: `0 0 60px 20px ${alpha(GREEN, 85)}`,
                zIndex: 5,
              }}
            />
          ) : null}

          <div>
            <span style={{ color: CYAN }}>› </span>curl -H &quot;Authorization:{' '}
            {redacted ? (
              <span style={{ backgroundColor: RED, color: DARK, fontWeight: 900, padding: '4px 18px', borderRadius: 10, letterSpacing: 1 }}>
                [REDACTED]
              </span>
            ) : (
              <span style={{ color: RED }}>Bearer eyJhbGciOiJIUzI1NiJ9…</span>
            )}
            &quot;
          </div>
          <div style={{ marginTop: 10, color: '#94a3b8' }}>
            HTTP/2 200 · token=
            {redacted ? (
              <span style={{ backgroundColor: RED, color: DARK, fontWeight: 900, padding: '4px 18px', borderRadius: 10, letterSpacing: 1 }}>
                [REDACTED]
              </span>
            ) : (
              <span style={{ color: AMBER }}>ghp_9xK2mP7qR4vW8zL1…</span>
            )}
          </div>
        </div>

        <div
          style={{
            marginTop: 52,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            opacity: stamp,
            transform: `translateY(${(1 - stamp) * 32}px)`,
          }}
        >
          <div>
            <div className="font-sans" style={{ fontSize: 96, fontWeight: 850, letterSpacing: -3, color: '#ffffff', lineHeight: 1 }}>
              SHARE <span style={{ color: GREEN }}>SAFELY.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 14, fontSize: 32, color: '#cbd5e1' }}>
              本地自动脱敏 · 会话书签 · 面板只读锁定
            </div>
          </div>
          <div style={{ display: 'flex', gap: 16 }}>
            <div
              className="font-mono"
              style={{
                display: 'inline-flex',
                alignItems: 'center',
                gap: 12,
                padding: '18px 28px',
                borderRadius: 18,
                fontSize: 24,
                fontWeight: 700,
                color: GREEN,
                backgroundColor: alpha(GREEN, 16),
                border: `1.5px solid ${alpha(GREEN, 50)}`,
                boxShadow: `0 0 36px ${alpha(GREEN, 22)}`,
              }}
            >
              <ShieldIcon size={28} color={GREEN} /> 2 secrets stripped
            </div>
            <div
              className="font-mono"
              style={{
                display: 'inline-flex',
                alignItems: 'center',
                gap: 12,
                padding: '18px 28px',
                borderRadius: 18,
                fontSize: 24,
                fontWeight: 700,
                color: AMBER,
                backgroundColor: alpha(AMBER, 16),
                border: `1.5px solid ${alpha(AMBER, 50)}`,
              }}
            >
              <LockIcon size={26} color={AMBER} /> Read Only
            </div>
          </div>
        </div>
      </div>
    </AbsoluteFill>
  );
};

// Beat 5 (1230–1590f / 6s): 3-Beat Hard-Cut Montage with luminous aurora studios.
export const BeatFilesMontage = ({ frame, fps }: BeatProps) => {
  if (frame < 120) {
    const enter = pop(frame, fps, 0, SPRING.snappy);
    const query = 'src/session.ts'.slice(0, typedLength('src/session.ts', frame, 8, 52));
    const pick = pop(frame, fps, 62, SPRING.snappy);
    return (
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
        <AuroraField frame={frame + 900} fps={fps} palette={[BLUE, CYAN, VIOLET]} intensity={1.35} />
        <AnamorphicFlare color={CYAN} top="50%" opacity={0.65} width={1680} />
        <div
          style={{
            position: 'relative',
            width: 1360,
            borderRadius: 28,
            backgroundColor: DARK_CARD,
            border: `2px solid ${alpha(CYAN, 58)}`,
            boxShadow: `inset 0 1px 0 rgba(255,255,255,0.22), 0 50px 140px rgba(0,0,0,0.72), 0 0 100px ${alpha(BLUE, 34)}`,
            overflow: 'hidden',
            transform: `scale(${mix(0.92, 1.03, enter)})`,
          }}
        >
          <SpecularSweep progress={ramp(frame, [0, 120])} opacity={0.18} />
          <div style={{ padding: '32px 40px', display: 'flex', alignItems: 'center', gap: 22, borderBottom: `1px solid ${DARK_LINE}` }}>
            <SearchIcon size={40} color={CYAN} />
            <span className="font-mono" style={{ fontSize: 44, fontWeight: 600, color: '#ffffff' }}>
              {query || 'Find across all projects…'}
            </span>
            <span className="font-mono" style={{ marginLeft: 'auto', fontSize: 24, color: '#64748b' }}>⌘P</span>
          </div>
          <div style={{ padding: '20px 28px' }}>
            <div
              style={{
                padding: '22px 26px',
                borderRadius: 18,
                backgroundColor: alpha(CYAN, 18 * pick),
                border: `1.5px solid ${alpha(CYAN, 55 * pick)}`,
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'space-between',
              }}
            >
              <span className="font-mono" style={{ fontSize: 32, color: '#ffffff', fontWeight: 700 }}>src/session.ts:43</span>
              <span className="font-mono" style={{ fontSize: 24, color: CYAN }}>atlas · jump to line</span>
            </div>
            <div style={{ padding: '18px 26px', display: 'flex', justifyContent: 'space-between', color: '#64748b', fontSize: 26 }} className="font-mono">
              <span>src/config/navigation.ts</span>
              <span>docs-site</span>
            </div>
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  if (frame < 240) {
    const local = frame - 120;
    const fan = pop(local, fps, 0, SPRING.snappy);
    return (
      <AbsoluteFill
        style={{
          backgroundColor: '#ffffff',
          backgroundImage: 'radial-gradient(ellipse 75% 55% at 50% 0%, rgba(79,139,255,0.14), transparent 65%)',
          alignItems: 'center',
          justifyContent: 'center',
          perspective: 2200,
        }}
      >
        <div className="font-sans" style={{ position: 'absolute', top: 76, fontSize: 64, fontWeight: 800, letterSpacing: -2, color: '#0f172a' }}>
          Code. Markdown. Images. <span style={{ color: BLUE }}>Instant.</span>
        </div>

        <div style={{ display: 'flex', gap: 32, marginTop: 70, alignItems: 'center' }}>
          <div
            className="font-mono"
            style={{
              width: 520,
              height: 540,
              borderRadius: 26,
              padding: 32,
              backgroundColor: '#0c1220',
              color: '#e2e8f0',
              boxShadow: '0 34px 90px rgba(15,23,42,0.28)',
              transform: `rotateY(${mix(28, 12, fan)}deg) translateX(${(1 - fan) * -100}px)`,
              fontSize: 22,
              lineHeight: 1.8,
            }}
          >
            <div style={{ color: CYAN, fontSize: 18, marginBottom: 18 }}>src/session.ts</div>
            <div><span style={{ color: VIOLET }}>export function</span> reconnect() {'{'}</div>
            <div style={{ color: GREEN }}>  restoreScrollback();</div>
            <div>  attachTerminal();</div>
            <div>{'}'}</div>
          </div>

          <div
            className="font-sans"
            style={{
              width: 540,
              height: 580,
              borderRadius: 26,
              padding: 36,
              backgroundColor: '#ffffff',
              border: '1.5px solid rgba(15,23,42,0.12)',
              boxShadow: '0 40px 100px rgba(15,23,42,0.18)',
              transform: `scale(${mix(0.88, 1.04, fan)})`,
            }}
          >
            <div style={{ display: 'flex', alignItems: 'center', gap: 20 }}>
              <Img src={icon} style={{ width: 78, height: 78 }} />
              <div>
                <div style={{ fontSize: 34, fontWeight: 800, color: '#0f172a' }}>README.md</div>
                <div style={{ fontSize: 20, color: '#64748b' }}>Live Markdown Preview</div>
              </div>
            </div>
            <div style={{ marginTop: 32, fontSize: 24, lineHeight: 1.8, color: '#334155' }}>
              • Syntax highlight &amp; line wrap<br />
              • Auto draft recovery<br />
              • Finder drag-and-drop import
            </div>
          </div>

          <div
            style={{
              width: 500,
              height: 540,
              borderRadius: 26,
              backgroundColor: '#f1f5f9',
              border: '1.5px solid rgba(15,23,42,0.08)',
              boxShadow: '0 34px 90px rgba(15,23,42,0.14)',
              display: 'flex',
              flexDirection: 'column',
              alignItems: 'center',
              justifyContent: 'center',
              gap: 24,
              transform: `rotateY(${mix(-28, -12, fan)}deg) translateX(${(1 - fan) * 100}px)`,
            }}
          >
            <Img src={icon} style={{ width: 230, height: 230 }} />
            <span className="font-mono" style={{ fontSize: 20, color: '#0284c7', fontWeight: 700 }}>PNG · HEIC · WebP ≤ 64 MiB</span>
          </div>
        </div>
      </AbsoluteFill>
    );
  }

  const local = frame - 240;
  const popIn = pop(local, fps, 0, SPRING.snappy);
  const restored = pop(local, fps, 48, SPRING.bouncy);

  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', overflow: 'hidden' }}>
      <AuroraField frame={frame + 1200} fps={fps} palette={[GREEN, CYAN, '#0d9488']} intensity={1.35} baseColor="#03120f" />
      <AnamorphicFlare color={GREEN} top="54%" opacity={0.75} width={1700} />
      <div style={{ position: 'relative', textAlign: 'center', transform: `scale(${mix(0.92, 1, popIn)})` }}>
        <div style={{ display: 'inline-flex', alignItems: 'center', gap: 16, padding: '12px 26px', borderRadius: 999, backgroundColor: alpha(GREEN, 18), border: `1px solid ${alpha(GREEN, 50)}`, color: GREEN, fontSize: 24 }} className="font-mono">
          <FolderIcon size={26} color={GREEN} /> lab · SSH Remote Editor
        </div>
        <div className="font-sans" style={{ marginTop: 32, fontSize: 112, fontWeight: 850, letterSpacing: -3.5, color: '#ffffff', lineHeight: 1.05, textShadow: `0 0 80px ${alpha(GREEN, 32)}` }}>
          Edit remote.<br />
          <span style={{ color: GREEN }}>Undo anything.</span>
        </div>
        <div
          className="font-mono"
          style={{
            marginTop: 42,
            display: 'inline-flex',
            alignItems: 'center',
            gap: 14,
            padding: '18px 34px',
            borderRadius: 18,
            backgroundColor: 'rgba(6, 36, 28, 0.9)',
            border: `1.5px solid ${alpha(GREEN, 60)}`,
            boxShadow: `0 0 50px ${alpha(GREEN, 28)}`,
            fontSize: 28,
            color: '#ffffff',
            opacity: restored,
            transform: `translateY(${(1 - restored) * 20}px)`,
          }}
        >
          <span style={{ color: GREEN }}>✓</span> Restored from .zshell-trash
        </div>
      </div>
    </AbsoluteFill>
  );
};
