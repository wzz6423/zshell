import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { Keycap, SceneLabel } from '../components/Hud';
import { CheckIcon, ReturnIcon } from '../components/Icons';
import { BorderBeam } from '../components/MotionPrimitives';
import { Cursor, JsonLines, PromptLine } from '../components/Terminal';
import { Workspace } from '../components/Workspace';
import { AGENT_RUN, AGENT_STATE_AT, DEMO_COMMANDS, HUDS, PROMPT, TEST_RUN, type StreamLine } from '../data/commands';
import { during, linear, pop, SPRING, track, zoomSeamIn, type Keyframe } from '../lib/motion';
import { cursorOpacity } from '../lib/typing';
import { alpha, color } from '../theme';
import { HEIGHT, SCENES, WIDTH } from '../timeline';

const FONT = 18.5;
const LINE = 1.68;
const SPLIT_AT = DEMO_COMMANDS[0].enterAt + 6;

const TONE = { muted: color.muted, red: color.red, green: color.green, fg: color.fg };

const Stream = ({ lines, frame }: { lines: StreamLine[]; frame: number }) => (
  <>
    {lines
      .filter((line) => frame >= line.at)
      .map((line) => (
        <div key={line.text} style={{ whiteSpace: 'pre', color: TONE[line.tone ?? 'muted'], opacity: linear(frame, [line.at, line.at + 5]) }}>
          {line.text}
        </div>
      ))}
  </>
);

const LeftPane = ({ frame, cursorFrame }: { frame: number; cursorFrame: number }) => {
  const focusAlpha = linear(frame, [SPLIT_AT, SPLIT_AT + 20]);
  return (
    <div
      className="font-mono"
      style={{
        position: 'relative',
        height: '100%',
        padding: '22px 26px',
        fontSize: FONT,
        lineHeight: LINE,
        // The invoking pane keeps focus for the whole run; the crisp top & inset ring says so.
        boxShadow: `inset 0 0 0 1.5px ${alpha(color.blue, 24 * focusAlpha)}`,
      }}
    >
      <div style={{ color: color.faint }}>
        {PROMPT.cwd} <span style={{ color: color.violet, fontWeight: 600 }}>{PROMPT.branch}</span>
      </div>
      {DEMO_COMMANDS.map((command, index) => {
        const previous = DEMO_COMMANDS[index - 1];
        if (previous && frame < previous.outputAt + 8) return null;
        const entered = frame >= command.enterAt;
        const printed = frame >= command.outputAt;
        return (
          <div key={command.id} style={{ marginBottom: FONT * 0.65 }}>
            <PromptLine text={command.command} frame={frame} from={command.typeFrom} to={command.typeTo} showCursor={!entered} />
            {entered && !printed ? <Cursor opacity={cursorOpacity(cursorFrame, false)} tone={color.muted} /> : null}
            {printed ? (
              <JsonLines
                lines={command.output}
                emphasize={command.emphasize}
                style={{ opacity: linear(frame, [command.outputAt, command.outputAt + 6]) }}
              />
            ) : null}
          </div>
        );
      })}
      {frame >= DEMO_COMMANDS[DEMO_COMMANDS.length - 1].outputAt + 8 ? (
        <div>
          <span style={{ color: color.cyan, fontWeight: 700 }}>{PROMPT.symbol} </span>
          <Cursor opacity={cursorOpacity(cursorFrame, false)} />
        </div>
      ) : null}
      <BorderBeam
        id="workflow-focus-pane"
        frame={cursorFrame}
        radius={4}
        colorFrom="#0891b2"
        colorTo="#0071e3"
        duration={150}
        strokeWidth={2}
        opacity={focusAlpha * 0.7}
      />
    </div>
  );
};

const phaseAt = (frame: number): keyof typeof AGENT_STATE_AT | null => {
  if (frame >= AGENT_STATE_AT.done) return 'done';
  if (frame >= AGENT_STATE_AT.working) return 'working';
  if (frame >= AGENT_STATE_AT.created) return 'created';
  return null;
};

// Shared with the next scene, which freezes this window on its last frame
// before tilting it, so the cut between the two is invisible.
export const WorkflowWindow = ({ frame, fps, cursorFrame = 0 }: { frame: number; fps: number; cursorFrame?: number }) => {
  const phase = phaseAt(frame);
  const changedAt = phase ? AGENT_STATE_AT[phase] : 0;
  return (
    <Workspace
      split={Math.min(1, pop(frame, fps, SPLIT_AT, SPRING.snappy))}
      rightTitle={phase ? 'codex' : 'make test'}
      agent={phase}
      agentPulse={phase ? during(frame, changedAt, changedAt + 46, 12) : 0}
      left={<LeftPane frame={frame} cursorFrame={cursorFrame} />}
      right={
        <div className="font-mono" style={{ padding: '16px 20px', fontSize: 16.5, lineHeight: LINE }}>
          <Stream lines={TEST_RUN} frame={frame} />
          <Stream lines={AGENT_RUN} frame={frame} />
        </div>
      }
    />
  );
};

// Pull the final camera release earlier so zoom and focus fully settle to 1.0
// before Scene 3 tilts this exact window into its 3D stack.
const CAMERA_AT = [26, 186, 300, 456, 492, 598];
const keyframes = (values: number[]): Keyframe[] => values.map((to, index) => ({ at: CAMERA_AT[index], to }));
const ZOOM = keyframes([1.24, 1, 1.18, 1.04, 1.18, 1]);
const FOCUS_X = keyframes([810, 960, 865, 960, 865, 960]);
const FOCUS_Y = keyframes([420, 540, 445, 540, 472, 540]);

const STEPS = ['+pane split --wait', '+agent start', '+agent prompt'];

export const Workflow = () => {
  const rawFrame = useCurrentFrame();
  const tempo = 780 / SCENES.workflow.duration;
  const frame = rawFrame * tempo;
  const fps = useVideoConfig().fps * tempo;

  // Z-forward entry matches Scene 1's Z-forward exit (Vector Law: same sign on Z).
  const seamIn = zoomSeamIn(rawFrame, 18, 'push', 10);
  const zoom = track(frame, fps, 1, ZOOM);
  const focusX = track(frame, fps, WIDTH / 2, FOCUS_X);
  const focusY = track(frame, fps, HEIGHT / 2, FOCUS_Y);
  const chrome = during(frame, 12, 764, 16);
  const active = DEMO_COMMANDS.findLastIndex((command) => frame >= command.typeFrom - 14);
  const pressed = Math.max(...DEMO_COMMANDS.map((command) => during(frame, command.enterAt - 3, command.enterAt + 16, 5)));

  // Dock HUD callouts in the clear top-right margin so terminal text is never occluded at any zoom.
  const activeHud = HUDS.find((hud) => frame >= hud.from && frame <= hud.to);

  return (
    <AbsoluteFill>
      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          opacity: seamIn.opacity,
          transform: `translate(${(WIDTH / 2 - focusX) * zoom}px, ${(HEIGHT / 2 - focusY) * zoom}px) scale(${zoom * seamIn.scale})`,
          filter: seamIn.blur > 0.15 ? `blur(${seamIn.blur.toFixed(2)}px)` : undefined,
        }}
      >
        <WorkflowWindow frame={frame} fps={fps} cursorFrame={rawFrame} />
      </AbsoluteFill>

      <SceneLabel index="02" en="Core workflow" zh="核心工作流" opacity={chrome} />

      {activeHud ? (() => {
        const hudIn = pop(frame, fps, activeHud.from, SPRING.snappy);
        const hudOut = linear(frame, [activeHud.to - 12, activeHud.to], [1, 0]);
        const progress = Math.min(hudIn, hudOut);
        const tone = color[activeHud.tone];
        return (
          <div
            className="font-sans"
            style={{
              position: 'absolute',
              right: 72,
              top: 38,
              display: 'flex',
              alignItems: 'center',
              gap: 14,
              padding: '11px 20px',
              borderRadius: 14,
              backgroundColor: 'rgba(255, 255, 255, 0.90)',
              backdropFilter: 'blur(20px) saturate(180%)',
              WebkitBackdropFilter: 'blur(20px) saturate(180%)',
              border: `1px solid ${alpha(tone, 42)}`,
              boxShadow: `0 16px 42px ${alpha(color.shadow, 12)}, inset 0 1px 0 rgba(255, 255, 255, 0.95)`,
              opacity: Math.min(1, progress * 1.4) * chrome,
              transform: `translateX(${(1 - hudIn) * 26}px) scale(${0.95 + progress * 0.05})`,
            }}
          >
            <span style={{ width: 10, height: 10, borderRadius: 999, backgroundColor: tone, boxShadow: `0 0 14px ${tone}` }} />
            <div>
              <div style={{ fontSize: 19, fontWeight: 650, color: color.fg, whiteSpace: 'nowrap', lineHeight: 1.2 }}>{activeHud.en}</div>
              <div style={{ marginTop: 2, fontSize: 14.5, color: tone, fontWeight: 500, whiteSpace: 'nowrap' }}>{activeHud.zh}</div>
            </div>
          </div>
        );
      })() : null}

      <div
        style={{
          position: 'absolute',
          left: 56,
          bottom: 28,
          display: 'flex',
          alignItems: 'center',
          gap: 16,
          padding: '10px 16px',
          borderRadius: 16,
          // The zoomed window slides underneath, so the strip needs its own frosted ground.
          backgroundColor: 'rgba(255, 255, 255, 0.90)',
          backdropFilter: 'blur(18px) saturate(180%)',
          WebkitBackdropFilter: 'blur(18px) saturate(180%)',
          border: `1px solid rgba(255, 255, 255, 0.95)`,
          boxShadow: `0 14px 40px ${alpha(color.shadow, 13)}`,
          opacity: chrome,
        }}
      >
        <Keycap pressed={pressed} size={17}>
          <ReturnIcon size={19} />
          return
        </Keycap>
        {STEPS.map((step, index) => {
          const isDone = index < active || (index === DEMO_COMMANDS.length - 1 && frame >= DEMO_COMMANDS[index].outputAt);
          const isActive = index === active && !isDone;
          return (
            <span
              key={step}
              className="font-mono"
              style={{
                display: 'inline-flex',
                alignItems: 'center',
                gap: 7,
                fontSize: 16,
                padding: '6px 12px',
                borderRadius: 9,
                color: isActive ? color.fg : isDone ? color.green : color.faint,
                backgroundColor: isActive ? alpha(color.blue, 11) : isDone ? alpha(color.green, 9) : 'transparent',
                border: `1px solid ${isActive ? alpha(color.blue, 36) : isDone ? alpha(color.green, 28) : 'transparent'}`,
              }}
            >
              {isDone ? (
                <CheckIcon size={15} color={color.green} strokeWidth={2.5} />
              ) : (
                <span style={{ color: isActive ? color.blue : color.faint, fontWeight: 700 }}>0{index + 1}</span>
              )}
              {step}
            </span>
          );
        })}
      </div>
    </AbsoluteFill>
  );
};
