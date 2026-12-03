import type { CSSProperties, ReactNode } from 'react';
import { AbsoluteFill } from 'remotion';
import { EASE_POWER2_OUT, EASE_POWER3_IN, EASE_POWER3_IN_OUT, EASE_POWER3_OUT, linear, mix } from '../lib/motion';

export type CursorWaypoint = {
  at: number;
  x: number;
  y: number;
  ease?: 'inOut' | 'out' | 'in';
};

// Video-scale macOS vector arrow cursor (HyperFrames cursor doctrine):
// physical off-screen entry/exit, tip hot-spot targeting (18.75% 12.5%),
// asymmetric 1:2 click squash/release, and subtle click ripple.
export const OversizedCursor = ({
  frame,
  waypoints,
  clicks = [],
  size = 64,
  rippleColor = '#0071e3',
}: {
  frame: number;
  waypoints: readonly CursorWaypoint[];
  clicks?: readonly number[];
  size?: number;
  rippleColor?: string;
}) => {
  if (waypoints.length === 0) return null;
  const first = waypoints[0];
  const last = waypoints[waypoints.length - 1];
  if (frame < first.at || frame > last.at) return null;

  let x = first.x;
  let y = first.y;
  for (let i = 0; i < waypoints.length - 1; i++) {
    const a = waypoints[i];
    const b = waypoints[i + 1];
    if (frame >= a.at && frame <= b.at) {
      const span = Math.max(1, b.at - a.at);
      const raw = (frame - a.at) / span;
      const eased =
        b.ease === 'in'
          ? EASE_POWER3_IN(raw)
          : b.ease === 'out'
            ? EASE_POWER3_OUT(raw)
            : EASE_POWER3_IN_OUT(raw);
      x = mix(a.x, b.x, eased);
      y = mix(a.y, b.y, eased);
      break;
    }
  }

  let scale = 1;
  let activeRipple = -1;
  for (const clickAt of clicks) {
    const dt = frame - clickAt;
    if (dt >= -5 && dt < 0) {
      const t = (dt + 5) / 5;
      scale = Math.min(scale, mix(1, 0.84, EASE_POWER3_IN(t)));
    } else if (dt >= 0 && dt <= 11) {
      const t = dt / 11;
      scale = Math.min(scale, mix(0.84, 1.0, EASE_POWER3_OUT(t)));
    }
    if (dt >= 0 && dt <= 24) {
      activeRipple = dt / 24;
    }
  }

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
            opacity: (1 - EASE_POWER2_OUT(activeRipple)) * 0.72,
            transform: `scale(${0.28 + EASE_POWER3_OUT(activeRipple) * 1.15})`,
          }}
        />
      ) : null}
      <div
        style={{
          position: 'absolute',
          left: x - tipOffsetX,
          top: y - tipOffsetY,
          width: size,
          height: size,
          transformOrigin: `${tipOffsetX}px ${tipOffsetY}px`,
          transform: `scale(${scale})`,
          filter: 'drop-shadow(0 8px 18px rgba(15, 23, 42, 0.28))',
        }}
      >
        <svg viewBox="0 0 32 32" width={size} height={size} fill="none">
          <path
            d="M6 4 L6 26 L11.8 20.6 L15.6 28.4 L19.1 26.8 L15.3 19 L22.8 19 Z"
            fill="#111318"
            stroke="#ffffff"
            strokeWidth="2.1"
            strokeLinejoin="round"
          />
        </svg>
      </div>
    </div>
  );
};

// Magic UI–inspired BorderBeam re-implemented deterministically in pure frame-driven SVG.
export const BorderBeam = ({
  id,
  frame,
  radius = 24,
  colorFrom = '#0071e3',
  colorTo = '#6d28d9',
  duration = 150,
  strokeWidth = 2,
  length = 220,
  opacity = 0.85,
}: {
  id: string;
  frame: number;
  radius?: number;
  colorFrom?: string;
  colorTo?: string;
  duration?: number;
  strokeWidth?: number;
  length?: number;
  opacity?: number;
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
  baseColor = 'rgba(0, 113, 227, 0.22)',
  pulseColor = '#0071e3',
  strokeWidth = 3.5,
  pulseLength = 180,
}: {
  id: string;
  d: string;
  progress: number;
  baseColor?: string;
  pulseColor?: string;
  strokeWidth?: number;
  pulseLength?: number;
}) => {
  const clamped = Math.max(0, Math.min(1, progress));
  const pulseOffset = 1000 - clamped * (1000 + pulseLength);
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

export type SeamMode = 'wipe-left' | 'zoom-push' | 'dissolve';

// Zero-flash overlapping transition compositor: keeps the outgoing full-bleed
// beat completely opaque underneath while the incoming beat sweeps or pushes
// across, guaranteeing 100% pixel coverage with zero exposed white backdrop frames.
export const OverlapTransition = ({
  progress,
  mode = 'wipe-left',
  outgoing,
  incoming,
}: {
  progress: number;
  mode?: SeamMode;
  outgoing: ReactNode;
  incoming: ReactNode;
}) => {
  const t = Math.max(0, Math.min(1, progress));
  const p = EASE_POWER3_IN_OUT(t);

  if (mode === 'zoom-push') {
    const inOpacity = linear(p, [0.08, 0.92]);
    return (
      <AbsoluteFill style={{ overflow: 'hidden' }}>
        <AbsoluteFill style={{ zIndex: 1, transform: `scale(${1 + 0.14 * p})` }}>
          {outgoing}
        </AbsoluteFill>
        <AbsoluteFill
          style={{
            zIndex: 2,
            opacity: inOpacity,
            transform: `scale(${0.92 + 0.08 * p})`,
          }}
        >
          {incoming}
        </AbsoluteFill>
      </AbsoluteFill>
    );
  }

  if (mode === 'dissolve') {
    // Cosine ease keeps luminance velocity evenly distributed across light/dark transitions.
    const smooth = 0.5 - 0.5 * Math.cos(Math.PI * t);
    return (
      <AbsoluteFill style={{ overflow: 'hidden' }}>
        <AbsoluteFill style={{ zIndex: 1 }}>{outgoing}</AbsoluteFill>
        <AbsoluteFill style={{ zIndex: 2, opacity: smooth }}>{incoming}</AbsoluteFill>
      </AbsoluteFill>
    );
  }

  // Default: 'wipe-left' — incoming sweeps across 1920 -> 0 while outgoing drifts
  // gently left (0 -> -340px). Because 1920 - 1920p <= 1920 - 340p for every
  // p in [0, 1], no edge gap or backdrop flash can ever appear.
  const outStyle: CSSProperties = {
    zIndex: 1,
    transform: `translateX(${-340 * p}px)`,
    filter: p > 0.01 ? `brightness(${(1 - 0.06 * p).toFixed(3)})` : undefined,
  };
  const inStyle: CSSProperties = {
    zIndex: 2,
    transform: `translateX(${(1 - p) * 1920}px)`,
    boxShadow: t > 0.01 && t < 0.99 ? '-32px 0 80px rgba(15, 23, 42, 0.16)' : undefined,
  };

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <AbsoluteFill style={outStyle}>{outgoing}</AbsoluteFill>
      <AbsoluteFill style={inStyle}>{incoming}</AbsoluteFill>
    </AbsoluteFill>
  );
};
