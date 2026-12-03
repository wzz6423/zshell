import { Easing, interpolate, spring, type SpringConfig } from 'remotion';

export const SPRING = {
  smooth: { damping: 200, mass: 1, stiffness: 100 },
  snappy: { damping: 26, mass: 0.8, stiffness: 190 },
  bouncy: { damping: 13, mass: 0.9, stiffness: 150 },
  camera: { damping: 34, mass: 1.4, stiffness: 70 },
} satisfies Record<string, Partial<SpringConfig>>;

const EASE = Easing.bezier(0.22, 1, 0.36, 1);

// Deterministic easing primitives matching HyperFrames / GSAP power curves.
export const EASE_POWER2_OUT = (t: number) => 1 - (1 - t) ** 2;
export const EASE_POWER3_IN = (t: number) => t * t * t;
export const EASE_POWER3_OUT = (t: number) => 1 - (1 - t) ** 3;
export const EASE_POWER3_IN_OUT = (t: number) =>
  t < 0.5 ? 4 * t * t * t : 1 - (-2 * t + 2) ** 3 / 2;
export const EASE_POWER4_OUT = (t: number) => 1 - (1 - t) ** 4;
export const EASE_EXPO_OUT = (t: number) => (t >= 1 ? 1 : 1 - 2 ** (-10 * t));

export const ramp = (
  frame: number,
  input: readonly [number, number],
  output: readonly [number, number] = [0, 1],
  easing: (t: number) => number = EASE,
) =>
  interpolate(frame, input, output, {
    easing,
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });

export const linear = (
  frame: number,
  input: readonly [number, number],
  output: readonly [number, number] = [0, 1],
) => ramp(frame, input, output, Easing.linear);

export const pop = (
  frame: number,
  fps: number,
  delay = 0,
  config: Partial<SpringConfig> = SPRING.snappy,
) => spring({ frame: frame - delay, fps, config });

// Visible between `from` and `to`, with a short ease on both edges.
export const during = (frame: number, from: number, to: number, edge = 18) =>
  Math.min(ramp(frame, [from, from + edge]), ramp(frame, [to - edge, to], [1, 0]));

export type Keyframe = { at: number; to: number; config?: Partial<SpringConfig> };

// Each keyframe adds a spring from the previous target to its own, so a move
// that starts before the last one settled blends instead of snapping.
export const track = (frame: number, fps: number, initial: number, keyframes: Keyframe[]) => {
  let value = initial;
  let previous = initial;
  for (const keyframe of keyframes) {
    const progress = spring({
      frame: frame - keyframe.at,
      fps,
      config: keyframe.config ?? SPRING.camera,
    });
    value += (keyframe.to - previous) * progress;
    previous = keyframe.to;
  }
  return value;
};

export const mix = (from: number, to: number, progress: number) => from + (to - from) * progress;

// Three-phase Nudge Curve (HyperFrames motion doctrine):
// 10% travel on power3.in (20% time) -> 65% linear glide (18% time) -> 25% power4.out settle (62% time).
export const nudgeCurve = (frame: number, from: number, to: number): number => {
  if (frame <= from) return 0;
  if (frame >= to) return 1;
  const p = (frame - from) / (to - from);
  if (p < 0.2) {
    return 0.1 * EASE_POWER3_IN(p / 0.2);
  }
  if (p < 0.38) {
    return 0.1 + 0.65 * ((p - 0.2) / 0.18);
  }
  return 0.75 + 0.25 * EASE_POWER4_OUT((p - 0.38) / 0.62);
};

// Waterfall arrival: decaying gap stagger + weight-scaled travel + soft opacity ease.
export const waterfallArrival = (
  frame: number,
  startFrame: number,
  index: number,
  weight: 'light' | 'normal' | 'heavy' = 'normal',
) => {
  let delay = 0;
  let gap = 5.5;
  for (let i = 0; i < index; i++) {
    delay += gap;
    gap *= 0.84;
  }
  const travel = weight === 'heavy' ? 18 : weight === 'light' ? 32 : 24;
  const duration = weight === 'heavy' ? 26 : weight === 'light' ? 18 : 22;
  const local = frame - (startFrame + delay);
  if (local <= 0) return { opacity: 0, y: travel };
  const p = Math.min(1, local / duration);
  return {
    opacity: EASE_POWER2_OUT(Math.min(1, local / 10)),
    y: travel * (1 - EASE_EXPO_OUT(p)),
  };
};

// Inverse-zoom arrival for hero typography / logo lockups over an already-opaque stage.
export const zoomSeamIn = (
  frame: number,
  duration = 28,
  mode: 'push' | 'pull' = 'pull',
  peakBlur = 10,
) => {
  const p = Math.max(0, Math.min(1, frame / duration));
  const eased = EASE_POWER4_OUT(p);
  const scale = mode === 'push' ? mix(0.84, 1.0, eased) : mix(1.20, 1.0, eased);
  const opacity = EASE_POWER2_OUT(Math.min(1, p / 0.5));
  const blur = peakBlur * (1 - EASE_POWER3_OUT(p));
  return { scale, opacity, blur };
};
