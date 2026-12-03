import { Easing, interpolate, spring, type SpringConfig } from 'remotion';

export const SPRING = {
  smooth: { damping: 200, mass: 1, stiffness: 100 },
  snappy: { damping: 26, mass: 0.8, stiffness: 190 },
  bouncy: { damping: 13, mass: 0.9, stiffness: 150 },
  camera: { damping: 34, mass: 1.4, stiffness: 70 },
} satisfies Record<string, Partial<SpringConfig>>;

const EASE = Easing.bezier(0.22, 1, 0.36, 1);

export const EASE_POWER2_IN = (t: number) => t * t;
export const EASE_POWER2_OUT = (t: number) => 1 - (1 - t) * (1 - t);
export const EASE_POWER3_IN = (t: number) => t * t * t;
export const EASE_POWER3_OUT = (t: number) => 1 - Math.pow(1 - t, 3);
export const EASE_POWER4_IN = (t: number) => t * t * t * t;
export const EASE_POWER4_OUT = (t: number) => 1 - Math.pow(1 - t, 4);
export const EASE_EXPO_OUT = (t: number) => (t >= 1 ? 1 : 1 - Math.pow(2, -10 * t));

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

// Three-phase slow-fast-slow group slide (HyperFrames Nudge Curve):
// 10% distance over 20% time (power3.in) -> 65% over 18% (linear burst) -> 25% over 62% (power4.out tail).
// Eliminates the abrupt stop of symmetric inOut curves on composed UI groups.
export const nudgeCurve = (frame: number, from: number, to: number) => {
  if (frame <= from) return 0;
  if (frame >= to) return 1;
  const u = (frame - from) / (to - from);
  if (u < 0.2) {
    return 0.1 * EASE_POWER3_IN(u / 0.2);
  }
  if (u < 0.38) {
    return 0.1 + 0.65 * ((u - 0.2) / 0.18);
  }
  return 0.75 + 0.25 * EASE_POWER4_OUT((u - 0.38) / 0.62);
};

export type WaterfallWeight = 'heavy' | 'normal' | 'light';

const WATERFALL_SPEC: Record<WaterfallWeight, { offset: number; duration: number }> = {
  heavy: { offset: 68, duration: 12 },
  normal: { offset: 46, duration: 9 },
  light: { offset: 32, duration: 7 },
};

// Staggered Y-arrival cascade with shrinking inter-item gaps (0.84 decay) and
// binary opacity ignition so fades never fight the velocity snap.
export const waterfallArrival = (
  frame: number,
  startFrame: number,
  index: number,
  weight: WaterfallWeight = 'normal',
) => {
  let delay = 0;
  let gap = 4.2;
  for (let i = 0; i < index; i++) {
    delay += gap;
    gap *= 0.84;
  }
  const { offset, duration } = WATERFALL_SPEC[weight];
  const local = frame - (startFrame + delay);
  if (local < 0) return { opacity: 0, y: offset };
  const t = Math.min(1, local / duration);
  return {
    opacity: 1,
    y: offset * (1 - EASE_POWER4_OUT(t)),
  };
};

// Velocity-matched partial-travel Cut-the-Curve entry (back half of power4.inOut).
// Ignites mid-flight at 0.35 opacity so there is zero dead frame after the cut.
export const cutCurveIn = (
  frame: number,
  duration = 18,
  travel = 230,
  direction: -1 | 1 = -1,
) => {
  if (frame >= duration) return { offset: 0, opacity: 1, blur: 0 };
  const t = Math.max(0, frame / duration);
  const eased = EASE_POWER4_OUT(t);
  return {
    offset: -direction * travel * (1 - eased),
    opacity: 0.35 + 0.65 * EASE_POWER3_OUT(Math.min(1, t * 1.6)),
    blur: 6 * (1 - eased),
  };
};

// Velocity-matched partial-travel Cut-the-Curve exit (front half of power4.inOut).
// Fades before travel ends so outgoing elements streak cleanly into the cut.
export const cutCurveOut = (
  frame: number,
  startFrame: number,
  duration = 16,
  travel = 230,
  direction: -1 | 1 = -1,
) => {
  if (frame <= startFrame) return { offset: 0, opacity: 1, blur: 0 };
  const t = Math.min(1, (frame - startFrame) / duration);
  const eased = EASE_POWER4_IN(t);
  return {
    offset: direction * travel * eased,
    opacity: Math.max(0, 1 - Math.min(1, t / 0.85)),
    blur: 6 * eased,
  };
};

// Z-axis scale-sign matched seam (push: both sides grow; pull / inverse-zoom: both sides shrink).
export const zoomSeamIn = (
  frame: number,
  duration = 26,
  mode: 'push' | 'pull' = 'push',
  peakBlur = 14,
) => {
  if (frame >= duration) return { scale: 1, opacity: 1, blur: 0 };
  const t = Math.max(0, frame / duration);
  const eased = EASE_EXPO_OUT(t);
  const startScale = mode === 'push' ? 0.78 : 1.24;
  return {
    scale: mix(startScale, 1, eased),
    opacity: mix(0.2, 1, eased),
    blur: peakBlur * (1 - eased),
  };
};

export const zoomSeamOut = (
  frame: number,
  startFrame: number,
  duration = 12,
  mode: 'push' | 'pull' = 'push',
  peakBlur = 14,
) => {
  if (frame <= startFrame) return { scale: 1, opacity: 1, blur: 0 };
  const t = Math.min(1, (frame - startFrame) / duration);
  const eased = EASE_POWER3_IN(t);
  const endScale = mode === 'push' ? 1.2 : 0.8;
  return {
    scale: mix(1, endScale, eased),
    // Separate linear opacity ramp prevents power3.in from holding opacity at 1 until the last frame.
    opacity: mix(1, 0.15, t),
    blur: peakBlur * eased,
  };
};
