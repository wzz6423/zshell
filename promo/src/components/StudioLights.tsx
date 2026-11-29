import type { CSSProperties } from 'react';
import { AbsoluteFill, random } from 'remotion';
import { alpha } from '../theme';

type AuroraPalette = readonly [string, string, string];

const DEFAULT_PALETTE: AuroraPalette = ['#22d3ee', '#3b82f6', '#a855f7'];

// Deterministic studio bokeh motes that drift upward and breathe smoothly.
const MOTES = Array.from({ length: 48 }, (_, i) => ({
  x: random(`studio-mote-x-${i}`),
  y: random(`studio-mote-y-${i}`),
  size: 4 + random(`studio-mote-s-${i}`) * 10,
  speed: 0.015 + random(`studio-mote-v-${i}`) * 0.025,
  phase: random(`studio-mote-p-${i}`) * Math.PI * 2,
  colorIndex: i % 3,
}));

// Volumetric multi-orb Apple Pro Studio lighting field so dark frames always
// have living depth, atmospheric color spill, and motion — never flat black.
export const AuroraField = ({
  frame,
  fps = 60,
  palette = DEFAULT_PALETTE,
  intensity = 1,
  showGrid = true,
  showMotes = true,
  baseColor = '#05070e',
}: {
  frame: number;
  fps?: number;
  palette?: AuroraPalette;
  intensity?: number;
  showGrid?: boolean;
  showMotes?: boolean;
  baseColor?: string;
}) => {
  const t = frame / fps;
  const [c1, c2, c3] = palette;

  const orb1X = 24 + Math.sin(t * 0.55) * 14;
  const orb1Y = 26 + Math.cos(t * 0.42) * 12;
  const orb2X = 76 + Math.cos(t * 0.48 + 1.2) * 15;
  const orb2Y = 62 + Math.sin(t * 0.38 + 0.6) * 14;
  const orb3X = 50 + Math.sin(t * 0.32 + 2.4) * 18;
  const orb3Y = 86 + Math.cos(t * 0.5 + 1.7) * 10;

  return (
    <AbsoluteFill style={{ backgroundColor: baseColor, overflow: 'hidden', pointerEvents: 'none' }}>
      {/* Orb 1: Key studio sweep */}
      <div
        style={{
          position: 'absolute',
          left: `${orb1X}%`,
          top: `${orb1Y}%`,
          width: 1180,
          height: 820,
          marginLeft: -590,
          marginTop: -410,
          borderRadius: '50%',
          background: `radial-gradient(circle, ${alpha(c1, 28 * intensity)} 0%, ${alpha(c1, 8 * intensity)} 42%, transparent 72%)`,
          transform: `scale(${1 + Math.sin(t * 0.8) * 0.08})`,
        }}
      />

      {/* Orb 2: Counter rim wash */}
      <div
        style={{
          position: 'absolute',
          left: `${orb2X}%`,
          top: `${orb2Y}%`,
          width: 1260,
          height: 880,
          marginLeft: -630,
          marginTop: -440,
          borderRadius: '50%',
          background: `radial-gradient(circle, ${alpha(c2, 26 * intensity)} 0%, ${alpha(c2, 7 * intensity)} 44%, transparent 72%)`,
          transform: `scale(${1 + Math.cos(t * 0.7) * 0.09})`,
        }}
      />

      {/* Orb 3: Deep under-glow */}
      <div
        style={{
          position: 'absolute',
          left: `${orb3X}%`,
          top: `${orb3Y}%`,
          width: 1320,
          height: 760,
          marginLeft: -660,
          marginTop: -380,
          borderRadius: '50%',
          background: `radial-gradient(circle, ${alpha(c3, 24 * intensity)} 0%, transparent 68%)`,
        }}
      />

      {/* Top overhead studio keylight */}
      <AbsoluteFill
        style={{
          background: `radial-gradient(ellipse 80% 42% at 50% -10%, ${alpha(c1, 18 * intensity)}, transparent 70%)`,
        }}
      />

      {/* Precision radial-masked micro-grid */}
      {showGrid ? (
        <AbsoluteFill
          style={{
            backgroundImage: `linear-gradient(rgba(255,255,255,0.05) 1px, transparent 1px), linear-gradient(90deg, rgba(255,255,255,0.05) 1px, transparent 1px)`,
            backgroundSize: '64px 64px',
            backgroundPosition: `${(frame * 0.25) % 64}px ${(frame * 0.14) % 64}px`,
            maskImage: 'radial-gradient(ellipse 76% 68% at 50% 48%, black 15%, transparent 100%)',
          }}
        />
      ) : null}

      {/* Floating soft bokeh light motes */}
      {showMotes ? (
        <AbsoluteFill>
          {MOTES.map((m, idx) => {
            const life = (m.y + t * m.speed) % 1;
            const fade = Math.sin(life * Math.PI);
            const c = palette[m.colorIndex];
            return (
              <span
                key={idx}
                style={{
                  position: 'absolute',
                  left: `${(m.x * 100 + Math.sin(t * 0.6 + m.phase) * 1.4 + 100) % 100}%`,
                  top: `${(1 - life) * 100}%`,
                  width: m.size,
                  height: m.size,
                  borderRadius: '50%',
                  background: `radial-gradient(circle, ${alpha(c, 75 * fade * intensity)} 0%, transparent 72%)`,
                  boxShadow: `0 0 ${m.size * 2.2}px ${alpha(c, 45 * fade * intensity)}`,
                }}
              />
            );
          })}
        </AbsoluteFill>
      ) : null}
    </AbsoluteFill>
  );
};

// Horizontal anamorphic lens streak behind hero typography or hardware bursts.
export const AnamorphicFlare = ({
  color = '#22d3ee',
  top = '50%',
  opacity = 1,
  width = 1600,
  scaleX = 1,
}: {
  color?: string;
  top?: number | string;
  opacity?: number;
  width?: number;
  scaleX?: number;
}) =>
  opacity <= 0.005 ? null : (
    <div
      style={{
        position: 'absolute',
        left: '50%',
        top,
        width,
        height: 120,
        marginLeft: -width / 2,
        marginTop: -60,
        pointerEvents: 'none',
        opacity,
        transform: `scaleX(${scaleX})`,
      }}
    >
      {/* Wide atmospheric bloom */}
      <div
        style={{
          position: 'absolute',
          inset: 0,
          background: `radial-gradient(ellipse 50% 45% at 50% 50%, ${alpha(color, 44)}, transparent 72%)`,
        }}
      />
      {/* Razor-thin bright core streak */}
      <div
        style={{
          position: 'absolute',
          left: '8%',
          right: '8%',
          top: '50%',
          height: 2,
          marginTop: -1,
          background: `linear-gradient(90deg, transparent 0%, ${alpha(color, 85)} 30%, #ffffff 50%, ${alpha(color, 85)} 70%, transparent 100%)`,
          boxShadow: `0 0 24px 4px ${alpha(color, 65)}`,
        }}
      />
    </div>
  );

// Moving diagonal glass sheen gliding across dark Apple Pro hardware/UI surfaces.
export const SpecularSweep = ({
  progress,
  opacity = 0.22,
  style,
}: {
  progress: number;
  opacity?: number;
  style?: CSSProperties;
}) => {
  const x = -60 + progress * 220;
  return (
    <div
      style={{
        position: 'absolute',
        inset: 0,
        pointerEvents: 'none',
        overflow: 'hidden',
        borderRadius: 'inherit',
        ...style,
      }}
    >
      <div
        style={{
          position: 'absolute',
          top: '-30%',
          bottom: '-30%',
          left: `${x}%`,
          width: '34%',
          background: `linear-gradient(108deg, transparent 0%, rgba(255,255,255,${opacity}) 50%, transparent 100%)`,
          transform: 'skewX(-18deg)',
        }}
      />
    </div>
  );
};
