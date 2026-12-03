import { AbsoluteFill, Easing, useCurrentFrame, useVideoConfig } from 'remotion';
import { Lockup } from '../components/Lockup';
import { BorderBeam } from '../components/MotionPrimitives';
import { Cursor } from '../components/Terminal';
import { Workspace } from '../components/Workspace';
import { PROMPT } from '../data/commands';
import { LEGACY_FILES, LEGACY_LINE_COUNT, type LegacyFile } from '../data/legacy';
import { TOKEN_COLOR, tokenizeRc } from '../lib/highlight';
import { during, linear, mix, nudgeCurve, pop, ramp, SPRING, zoomSeamOut } from '../lib/motion';
import { cursorOpacity } from '../lib/typing';
import { alpha, color } from '../theme';
import { SCENES } from '../timeline';

const COLLAPSE_FROM = 156;
const COLLAPSE_TO = 224;
const WINDOW_AT = 222;
const TITLE_AT = 276;
const FRAMES_PER_LINE = 6.5;

const LegacyPanel = ({ file, frame, fps }: { file: LegacyFile; frame: number; fps: number }) => {
  const enter = pop(frame, fps, file.at, SPRING.snappy);
  const collapse = ramp(frame, [COLLAPSE_FROM, COLLAPSE_TO], [0, 1], Easing.in(Easing.cubic));
  const shown = (frame - file.at - 6) / FRAMES_PER_LINE;

  return (
    <div
      className="font-mono"
      style={{
        position: 'absolute',
        left: '50%',
        top: '50%',
        width: 760,
        marginLeft: -380,
        marginTop: -170,
        borderRadius: 16,
        overflow: 'hidden',
        backgroundColor: 'rgba(255, 255, 255, 0.92)',
        border: `1px solid ${color.lineStrong}`,
        boxShadow: `0 36px 88px ${alpha(color.shadow, 15)}, inset 0 1px 0 rgba(255, 255, 255, 0.95)`,
        opacity: Math.min(1, enter * 1.6) * (1 - linear(frame, [COLLAPSE_TO - 18, COLLAPSE_TO])),
        filter: `blur(${collapse * 5}px)`,
        transform: `translate(${file.x * (1 - collapse)}px, ${file.y * (1 - collapse) + (1 - enter) * 58}px) rotate(${file.rotate + collapse * file.rotate * 14}deg) scale(${(0.9 + enter * 0.1) * (1 - collapse * 0.97)})`,
      }}
    >
      <div style={{ padding: '10px 18px', fontSize: 15, color: color.muted, backgroundColor: color.raised, borderBottom: `1px solid ${color.line}` }}>
        {file.name}
      </div>
      <div style={{ padding: '14px 18px', fontSize: 19, lineHeight: 1.7 }}>
        {file.lines.map((line, index) => (
          <div key={line} style={{ whiteSpace: 'pre', opacity: Math.max(0, Math.min(1, shown - index)) }}>
            {tokenizeRc(line).map((token, tokenIndex) => (
              <span key={tokenIndex} style={{ color: token.kind === 'plain' ? color.muted : TOKEN_COLOR[token.kind] }}>{token.text}</span>
            ))}
          </div>
        ))}
      </div>
    </div>
  );
};

export const Awakening = () => {
  const rawFrame = useCurrentFrame();
  const tempo = 420 / SCENES.awakening.duration;
  const frame = rawFrame * tempo;
  const fps = useVideoConfig().fps * tempo;

  const loneCursor = 1 - linear(frame, [20, 34]);
  const caption = during(frame, 64, COLLAPSE_FROM + 10, 16);
  const converge = during(frame, COLLAPSE_TO - 28, COLLAPSE_TO + 26, 18);
  const ringExpand = ramp(frame, [COLLAPSE_TO - 10, COLLAPSE_TO + 36]);
  const windowIn = pop(frame, fps, WINDOW_AT, SPRING.bouncy);
  // Three-phase Nudge Curve docks the workspace downward cleanly without abrupt braking.
  const settle = nudgeCurve(frame, TITLE_AT, TITLE_AT + 64);
  // Z-forward push into Scene 2 so the viewer dives directly into the live terminal.
  const seamOut = zoomSeamOut(rawFrame, SCENES.awakening.duration - 14, 14, 'push', 10);

  return (
    <AbsoluteFill
      style={{
        opacity: seamOut.opacity,
        transform: seamOut.scale !== 1 ? `scale(${seamOut.scale})` : undefined,
        filter: seamOut.blur > 0.15 ? `blur(${seamOut.blur.toFixed(2)}px)` : undefined,
      }}
    >
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', fontSize: 64, opacity: loneCursor }}>
        <Cursor opacity={cursorOpacity(rawFrame, false)} />
      </AbsoluteFill>

      {LEGACY_FILES.map((file) => (
        <LegacyPanel key={file.name} file={file} frame={frame} fps={fps} />
      ))}

      <div
        className="font-mono"
        style={{
          position: 'absolute',
          left: 0,
          right: 0,
          bottom: 80,
          textAlign: 'center',
          fontSize: 22,
          color: color.muted,
          opacity: caption,
        }}
      >
        <span style={{ color: color.amber, fontWeight: 700 }}>{LEGACY_FILES.length} files</span>
        {' · '}
        <span style={{ color: color.amber, fontWeight: 700 }}>{LEGACY_LINE_COUNT} lines</span> of glue to make a terminal feel like a workspace
      </div>

      {/* Optical convergence rings + soft radial core replacing the flat circle */}
      {converge > 0.01 ? (
        <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', pointerEvents: 'none' }}>
          <div
            style={{
              position: 'absolute',
              width: 240,
              height: 240,
              borderRadius: 999,
              background: `radial-gradient(circle, ${alpha(color.blue, 34 * converge)} 0%, ${alpha(color.cyan, 14 * converge)} 44%, transparent 72%)`,
              transform: `scale(${0.45 + converge * 1.4})`,
            }}
          />
          <div
            style={{
              position: 'absolute',
              width: 120,
              height: 120,
              borderRadius: 999,
              border: `1.5px solid ${alpha(color.blue, 55 * (1 - ringExpand))}`,
              transform: `scale(${0.35 + ringExpand * 4.2})`,
              opacity: ringExpand > 0 && ringExpand < 1 ? 1 : 0,
            }}
          />
          <div
            style={{
              position: 'absolute',
              width: 96,
              height: 96,
              borderRadius: 999,
              border: `1.5px solid ${alpha(color.violet, 40 * (1 - ringExpand))}`,
              transform: `scale(${0.2 + ringExpand * 2.8})`,
              opacity: ringExpand > 0 && ringExpand < 1 ? 1 : 0,
            }}
          />
        </AbsoluteFill>
      ) : null}

      {/* Hero workspace preview: remains crisp and legible on the 4.5s poster frame */}
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', perspective: 2200 }}>
        <div
          style={{
            position: 'relative',
            opacity: Math.min(1, windowIn * 1.5) * mix(1, 0.95, settle),
            transform: `translateY(${mix(0, 268, settle)}px) rotateX(${mix(0, 7, settle)}deg) scale(${mix(0.32, 0.88, windowIn) * mix(1, 0.67, settle)})`,
            transformOrigin: 'center center',
          }}
        >
          <Workspace
            titleRight={
              <span
                className="font-mono"
                style={{
                  padding: '3px 10px',
                  borderRadius: 999,
                  fontSize: 12.5,
                  fontWeight: 600,
                  color: color.blue,
                  backgroundColor: alpha(color.blue, 10),
                  border: `1px solid ${alpha(color.blue, 24)}`,
                }}
              >
                Ghostty · zsh · local
              </span>
            }
            left={
              <div className="font-mono" style={{ padding: '26px 32px', fontSize: 21, lineHeight: 1.8 }}>
                <div style={{ display: 'flex', alignItems: 'center', gap: 14, color: color.muted }}>
                  <span>{PROMPT.cwd}</span>
                  <span style={{ color: color.violet, fontWeight: 600 }}>{PROMPT.branch}</span>
                  <span style={{ color: color.green, fontSize: 16 }}>✓ clean</span>
                </div>
                <div style={{ marginTop: 6 }}>
                  <span style={{ color: color.cyan, fontWeight: 700 }}>{PROMPT.symbol} </span>
                  <span style={{ color: color.fg }}>zshell +pane split --right --wait</span>
                  <Cursor opacity={cursorOpacity(rawFrame, false)} />
                </div>
                <div style={{ marginTop: 18, display: 'flex', gap: 12, fontSize: 15 }}>
                  <span style={{ padding: '5px 12px', borderRadius: 8, backgroundColor: alpha(color.blue, 9), color: color.blue, fontWeight: 600 }}>⌘D Split</span>
                  <span style={{ padding: '5px 12px', borderRadius: 8, backgroundColor: alpha(color.violet, 9), color: color.violet, fontWeight: 600 }}>⌘⇧G Git</span>
                  <span style={{ padding: '5px 12px', borderRadius: 8, backgroundColor: alpha(color.green, 9), color: color.green, fontWeight: 600 }}>⌘P Palette</span>
                </div>
              </div>
            }
          />
          <BorderBeam
            id="awakening-workspace"
            frame={rawFrame}
            radius={18}
            colorFrom="#0071e3"
            colorTo="#0891b2"
            duration={160}
            opacity={Math.min(1, settle * 1.4)}
          />
        </div>
      </AbsoluteFill>

      <div style={{ position: 'absolute', left: 0, right: 0, top: 88, display: 'flex', justifyContent: 'center' }}>
        <Lockup at={(TITLE_AT + 4) / tempo} />
      </div>
    </AbsoluteFill>
  );
};
