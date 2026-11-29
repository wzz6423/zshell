import { AbsoluteFill, random, useCurrentFrame, useVideoConfig } from 'remotion';
import { alpha, color } from '../theme';
import { AuroraField } from './StudioLights';

const COUNT = 180;

// Seeded once at module scope: every frame draws the same luminous bokeh field,
// drifting smoothly across the entire 1:40 film with zero cuts on the backdrop.
const PARTICLES = Array.from({ length: COUNT }, (_, index) => ({
  x: random(`promo-particle-x-${index}`),
  rise: 0.2 + 0.65 * Math.pow(random(`promo-particle-rise-${index}`), 1.5),
  near: random(`promo-particle-depth-${index}`),
  offset: random(`promo-particle-offset-${index}`),
  speed: 0.014 + random(`promo-particle-speed-${index}`) * 0.011,
  sway: 0.34 + random(`promo-particle-sway-${index}`) * 0.26,
  phase: random(`promo-particle-phase-${index}`) * Math.PI * 2,
  tone: index % 3 === 0 ? color.cyan : index % 3 === 1 ? color.blue : color.violet,
}));

// Unified Apple Pro Obsidian Studio backdrop spanning all scenes (0:00–1:40).
export const Backdrop = () => {
  const frame = useCurrentFrame();
  const { fps, width, height } = useVideoConfig();
  const seconds = frame / fps;

  return (
    <AbsoluteFill>
      <AuroraField
        frame={frame}
        fps={fps}
        palette={['#22d3ee', '#3b82f6', '#8b5cf6']}
        intensity={1.05}
        showGrid
        showMotes={false}
      />

      <AbsoluteFill style={{ pointerEvents: 'none' }}>
        {PARTICLES.map((particle, index) => {
          const size = 6 + particle.near * 7;
          const travel = particle.rise * height;
          const life = (particle.offset + (seconds * particle.speed * height) / travel) % 1;
          const drift = (particle.x + seconds * 0.005) % 1;
          const fade = Math.min(1, life / 0.08) * Math.pow(1 - life, 1.35);
          const strength = (38 + particle.near * 44) * fade;
          return (
            <span
              key={index}
              style={{
                position: 'absolute',
                left: drift * width - size / 2 + Math.sin(seconds * particle.sway + particle.phase) * (10 + particle.near * 12),
                top: height - life * travel,
                width: size,
                height: size,
                borderRadius: '50%',
                background: `radial-gradient(circle closest-side, ${alpha(particle.tone, strength)} 0%, ${alpha(particle.tone, strength * 0.35)} 48%, transparent 100%)`,
              }}
            />
          );
        })}
      </AbsoluteFill>

      {/* Subtle cinematic edge vignette to keep focus centered */}
      <AbsoluteFill
        style={{
          background: 'radial-gradient(ellipse 82% 82% at 50% 50%, transparent 56%, rgba(2, 4, 10, 0.55) 100%)',
          pointerEvents: 'none',
        }}
      />
    </AbsoluteFill>
  );
};
