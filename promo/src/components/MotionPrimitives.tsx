import type { CSSProperties, ReactNode } from 'react';
import { AbsoluteFill } from 'remotion';
import {
  cutCurveIn,
  cutCurveOut,
  EASE_POWER2_IN,
  EASE_POWER2_OUT,
  EASE_POWER3_OUT,
  linear,
  mix,
  zoomSeamIn,
  zoomSeamOut,
} from '../lib/motion';

export type CursorWaypoint = {
  at: number;
  x: number;
  y: number;
  ease?: 'out' | 'in';
};

// HyperFrames-style oversized macOS cursor: enters physically from off-screen,
// glides to targets with tip-accurate hot-spot, executes an asymmetric 1:2 click tap
// that ignites UI changes on the same frame, and leaves physically without fading in place.
export const OversizedCursor = ({
  frame,
  waypoints,
  clicks = [],
  size = 68,
  dark = false,
  rippleColor = '#0071e3',
}: {
  frame: number;
  waypoints: readonly CursorWaypoint[];
  clicks?: readonly number[];
  size?: number;
  dark?: boolean;
  rippleColor?: string;
}) => {
  if (waypoints.length === 0 || frame < waypoints[0].at) return null;

  let x = waypoints[0].x;
  let y = waypoints[0].y;
  for (let i = 1; i < waypoints.length; i++) {
    const prev = waypoints[i - 1];
    const curr = waypoints[i];
    if (frame <= prev.at) break;
    if (frame >= curr.at) {
      x = curr.x;
      y = curr.y;
      continue;
    }
    const raw = (frame - prev.at) / Math.max(1, curr.at - prev.at);
    const t = curr.ease === 'in' ? EASE_POWER2_IN(raw) : EASE_POWER3_OUT(raw);
    x = mix(prev.x, curr.x, t);
    y = mix(prev.y, curr.y, t);
    break;
  }

  // Asymmetric 1:2 press/release tap (5f compress -> 11f release) anchored at arrow tip.
  let pressScale = 1;
  let activeRipple = -1;
  for (const clickAt of clicks) {
    const dt = frame - clickAt;
    if (dt >= 0 && dt < 5) {
      pressScale = mix(1, 0.84, EASE_POWER2_IN(dt / 5));
    } else if (dt >= 5 && dt < 16) {
      pressScale = mix(0.84, 1, EASE_POWER2_OUT((dt - 5) / 11));
    }
    if (dt >= 0 && dt <= 24) {
      activeRipple = dt / 24;
    }
  }

  // Hot-spot of the 24x24 arrow tip sits at (4.5, 3) => (18.75%, 12.5%).
  const tipOffsetX = size * 0.1875;
  const tipOffsetY = size * 0.125;

  return (
    <div style={{ position: 'absolute', inset: 0, pointerEvents: 'none', zIndex: 40 }}>
      {activeRipple >= 0 ? (
        <div
          style={{
            position: 'absolute',
            left: x,
            top: y,
            width: 84,
            height: 84,
            marginLeft: -42,
            marginTop: -42,
            borderRadius: 999,
            border: `2.5px solid ${rippleColor}`,
            opacity: (1 - activeRipple) * 0.75,
            transform: `scale(${0.28 + EASE_POWER3_OUT(activeRipple) * 1.15})`,
          }}
        />
      ) : null}

      <svg
        width={size}
        height={size}
        viewBox="0 0 24 24"
        style={{
          position: 'absolute',
          left: x - tipOffsetX,
          top: y - tipOffsetY,
          transformOrigin: '18.75% 12.5%',
          transform: `scale(${pressScale})`,
          filter: 'drop-shadow(0 8px 14px rgba(15, 23, 42, 0.28))',
        }}
      >
        <path
          d="M4.5 3L19 13.4L12.6 14.3L15.4 20.4L12.8 21.6L10 15.5L5.4 19.6Z"
          fill={dark ? '#ffffff' : '#111318'}
          stroke={dark ? '#111318' : '#ffffff'}
          strokeWidth={1.6}
          strokeLinejoin="round"
        />
      </svg>
    </div>
  );
};

// Magic UI–inspired deterministic specular border beam driven strictly by frame.
export const BorderBeam = ({
  id,
  frame,
  radius = 28,
  colorFrom = '#0071e3',
  colorTo = '#06b6d4',
  duration = 180,
  strokeWidth = 2,
  opacity = 0.85,
  length = 220,
}: {
  id: string;
  frame: number;
  radius?: number;
  colorFrom?: string;
  colorTo?: string;
  duration?: number;
  strokeWidth?: number;
  opacity?: number;
  length?: number;
}) => {
  if (opacity <= 0.01) return null;
  const phase = ((frame % duration) + duration) % duration;
  const offset = 1000 - (phase / duration) * 1000;
  return (
    <svg
      width="100%"
      height="100%"
      style={{
        position: 'absolute',
        inset: 0,
        pointerEvents: 'none',
        overflow: 'visible',
        zIndex: 6,
        opacity,
      }}
    >
      <defs>
        <linearGradient id={`beam-grad-${id}`} x1="0%" y1="0%" x2="100%" y2="100%">
          <stop offset="0%" stopColor={colorFrom} stopOpacity="0" />
          <stop offset="50%" stopColor={colorFrom} stopOpacity="0.95" />
          <stop offset="100%" stopColor={colorTo} stopOpacity="0.95" />
        </linearGradient>
      </defs>
      <rect
        x={strokeWidth / 2}
        y={strokeWidth / 2}
        width={`calc(100% - ${strokeWidth}px)`}
        height={`calc(100% - ${strokeWidth}px)`}
        rx={radius}
        ry={radius}
        fill="none"
        stroke={`url(#beam-grad-${id})`}
        strokeWidth={strokeWidth}
        strokeLinecap="round"
        pathLength={1000}
        strokeDasharray={`${length} ${1000 - length}`}
        strokeDashoffset={offset}
      />
    </svg>
  );
};

// Vibe Motion–inspired optical sheen / spotlight light sweep across hero surfaces.
export const LightSweep = ({
  frame,
  from,
  to,
  color = 'rgba(255, 255, 255, 0.55)',
  width = 240,
  opacity = 1,
}: {
  frame: number;
  from: number;
  to: number;
  color?: string;
  width?: number;
  opacity?: number;
}) => {
  if (frame < from || frame > to) return null;
  const t = linear(frame, [from, to]);
  const envelope = Math.sin(Math.PI * t);
  const leftPercent = mix(-28, 128, t);
  return (
    <div
      style={{
        position: 'absolute',
        inset: 0,
        overflow: 'hidden',
        pointerEvents: 'none',
        zIndex: 10,
        maskImage: 'radial-gradient(ellipse 72% 72% at 50% 50%, black 45%, transparent 100%)',
        WebkitMaskImage: 'radial-gradient(ellipse 72% 72% at 50% 50%, black 45%, transparent 100%)',
      }}
    >
      <div
        style={{
          position: 'absolute',
          top: '-30%',
          bottom: '-30%',
          left: `${leftPercent}%`,
          width,
          transform: 'rotate(20deg)',
          background: `linear-gradient(90deg, transparent 0%, ${color} 50%, transparent 100%)`,
          opacity: envelope * opacity,
        }}
      />
    </div>
  );
};

// Magic UI–inspired SVG directional data pulse travelling along a path.
export const AnimatedBeam = ({
  id,
  d,
  progress,
  baseColor,
  pulseColor,
  strokeWidth = 3.5,
  pulseLength = 180,
}: {
  id: string;
  d: string;
  progress: number;
  baseColor: string;
  pulseColor: string;
  strokeWidth?: number;
  pulseLength?: number;
}) => {
  const clamped = Math.max(0, Math.min(1, progress));
  const pulseOffset = 1000 - clamped * (1000 + pulseLength) + pulseLength;
  return (
    <g>
      <defs>
        <linearGradient id={`ab-${id}`} x1="0%" y1="0%" x2="100%" y2="0%">
          <stop offset="0%" stopColor={pulseColor} stopOpacity="0.1" />
          <stop offset="50%" stopColor={pulseColor} stopOpacity="1" />
          <stop offset="100%" stopColor="#ffffff" stopOpacity="0.95" />
        </linearGradient>
      </defs>
      <path
        d={d}
        fill="none"
        stroke={baseColor}
        strokeWidth={strokeWidth}
        strokeLinecap="round"
        pathLength={1000}
        strokeDasharray={1000}
        strokeDashoffset={1000 * (1 - Math.min(1, clamped * 1.35))}
      />
      {clamped > 0.02 && clamped < 0.99 ? (
        <path
          d={d}
          fill="none"
          stroke={`url(#ab-${id})`}
          strokeWidth={strokeWidth + 1.5}
          strokeLinecap="round"
          pathLength={1000}
          strokeDasharray={`${pulseLength} ${1000 - pulseLength}`}
          strokeDashoffset={pulseOffset}
        />
      ) : null}
    </g>
  );
};

export type SeamMode = 'cut-left' | 'zoom-push' | 'zoom-pull' | 'hard';

// Enforces HyperFrames Motion Doctrine across Sizzle Reel beats:
// consistent leftward current by default, reserved Z-vectors for dive/payoff,
// mid-motion exit & entry with matched velocity and zero mushy crossfades.
export const BeatStage = ({
  frame,
  duration,
  enter = 'cut-left',
  exit = 'cut-left',
  children,
}: {
  frame: number;
  duration: number;
  enter?: SeamMode;
  exit?: SeamMode;
  children: ReactNode;
}) => {
  let tx = 0;
  let scale = 1;
  let opacity = 1;
  let blur = 0;

  if (enter === 'cut-left' && frame < 18) {
    const s = cutCurveIn(frame, 18, 220, -1);
    tx += s.offset;
    opacity = Math.min(opacity, s.opacity);
    blur = Math.max(blur, s.blur);
  } else if ((enter === 'zoom-push' || enter === 'zoom-pull') && frame < 24) {
    const s = zoomSeamIn(frame, 24, enter === 'zoom-push' ? 'push' : 'pull', 12);
    scale *= s.scale;
    opacity = Math.min(opacity, s.opacity);
    blur = Math.max(blur, s.blur);
  }

  const exitStart = duration - (exit === 'cut-left' ? 14 : 12);
  if (exit === 'cut-left' && frame > exitStart) {
    const s = cutCurveOut(frame, exitStart, 14, 220, -1);
    tx += s.offset;
    opacity = Math.min(opacity, s.opacity);
    blur = Math.max(blur, s.blur);
  } else if ((exit === 'zoom-push' || exit === 'zoom-pull') && frame > exitStart) {
    const s = zoomSeamOut(frame, exitStart, 12, exit === 'zoom-push' ? 'push' : 'pull', 12);
    scale *= s.scale;
    opacity = Math.min(opacity, s.opacity);
    blur = Math.max(blur, s.blur);
  }

  const style: CSSProperties = {
    opacity,
    transform: tx !== 0 || scale !== 1 ? `translateX(${tx}px) scale(${scale})` : undefined,
    filter: blur > 0.15 ? `blur(${blur.toFixed(2)}px)` : undefined,
    willChange: 'transform, opacity, filter',
  };

  return <AbsoluteFill style={style}>{children}</AbsoluteFill>;
};
