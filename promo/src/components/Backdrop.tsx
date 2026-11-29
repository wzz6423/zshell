import { AbsoluteFill, random, useCurrentFrame, useVideoConfig } from 'remotion';
import { alpha, color } from '../theme';
import { SilkCanvas } from './GlassSurface';

const GRID = 64;
const COUNT = 140;

const PARTICLES = Array.from({ length: COUNT }, (_, index) => ({
  x: random(`promo-particle-x-${index}`),
  rise: 0.18 + 0.58 * Math.pow(random(`promo-particle-rise-${index}`), 1.6),
  near: random(`promo-particle-depth-${index}`),
  offset: random(`promo-particle-offset-${index}`),
  speed: 0.011 + random(`promo-particle-speed-${index}`) * 0.008,
  sway: 0.30 + random(`promo-particle-sway-${index}`) * 0.22,
  phase: random(`promo-particle-phase-${index}`) * Math.PI * 2,
}));

// Clean, airy Apple Studio pearlescent backdrop spanning every scene seamlessly.
export const Backdrop = () => {
  const frame = useCurrentFrame();
  const { fps, width, height } = useVideoConfig();
  const seconds = frame / fps;

  return (
    <AbsoluteFill>
      <SilkCanvas tone="pearl" />

      <AbsoluteFill style={{ pointerEvents: 'none' }}>
        {PARTICLES.map((particle, index) => {
          const size = 8;
          const travel = particle.rise * height;
          const life = (particle.offset + (seconds * particle.speed * height) / travel) % 1;
          const drift = (particle.x + seconds * 0.004) % 1;
          const fade = Math.min(1, life / 0.08) * Math.pow(1 - life, 1.5);
          const strength = (16 + particle.near * 20) * fade;
          return (
            <span
              key={index}
              style={{
                position: 'absolute',
                left: drift * width - size / 2 + Math.sin(seconds * particle.sway + particle.phase) * (8 + particle.near * 10),
                top: height - life * travel,
                width: size,
                height: size,
                borderRadius: '50%',
                background: `radial-gradient(circle closest-side, ${alpha(color.blue, strength)} 0%, transparent 100%)`,
              }}
            />
          );
        })}
      </AbsoluteFill>

      <AbsoluteFill
        style={{
          backgroundImage: `linear-gradient(${alpha(color.shadow, 4)} 1px, transparent 1px), linear-gradient(90deg, ${alpha(color.shadow, 4)} 1px, transparent 1px)`,
          backgroundSize: `${GRID}px ${GRID}px`,
          backgroundPosition: `${(frame * 0.07) % GRID}px ${(frame * 0.04) % GRID}px`,
          maskImage: 'radial-gradient(ellipse 75% 68% at 50% 45%, black 18%, transparent 100%)',
          pointerEvents: 'none',
        }}
      />
    </AbsoluteFill>
  );
};
