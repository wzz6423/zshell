import type { CSSProperties, ReactNode } from 'react';
import { AbsoluteFill } from 'remotion';

export type SilkTone = 'pearl' | 'mist' | 'lilac' | 'mint' | 'graphite';

const SILK_GRADIENTS: Record<SilkTone, { base: string; mesh: string }> = {
  pearl: {
    base: '#f5f6fa',
    mesh: 'radial-gradient(ellipse 90% 75% at 15% 10%, rgba(191, 219, 254, 0.42), transparent 62%), radial-gradient(ellipse 80% 70% at 88% 18%, rgba(221, 214, 254, 0.36), transparent 60%), radial-gradient(ellipse 85% 65% at 50% 95%, rgba(255, 255, 255, 0.9), transparent 65%)',
  },
  mist: {
    base: '#f2f6fc',
    mesh: 'radial-gradient(ellipse 95% 80% at 20% 15%, rgba(186, 230, 253, 0.48), transparent 60%), radial-gradient(ellipse 85% 75% at 85% 82%, rgba(199, 210, 254, 0.42), transparent 62%)',
  },
  lilac: {
    base: '#f6f5fc',
    mesh: 'radial-gradient(ellipse 90% 75% at 18% 20%, rgba(221, 214, 254, 0.48), transparent 60%), radial-gradient(ellipse 85% 75% at 84% 78%, rgba(251, 207, 232, 0.34), transparent 62%)',
  },
  mint: {
    base: '#f2faf7',
    mesh: 'radial-gradient(ellipse 90% 75% at 22% 16%, rgba(167, 243, 208, 0.42), transparent 60%), radial-gradient(ellipse 85% 75% at 82% 84%, rgba(186, 230, 253, 0.38), transparent 62%)',
  },
  // Restrained Apple Space Black graphite — clean architectural depth, zero neon.
  graphite: {
    base: '#111318',
    mesh: 'radial-gradient(ellipse 90% 70% at 50% 0%, rgba(148, 163, 184, 0.14), transparent 65%), radial-gradient(ellipse 80% 60% at 80% 100%, rgba(99, 102, 241, 0.10), transparent 65%)',
  },
};

// Full-bleed seamless silk studio backdrop — never uses small clipped divs.
export const SilkCanvas = ({ tone = 'pearl' }: { tone?: SilkTone }) => {
  const { base, mesh } = SILK_GRADIENTS[tone];
  return (
    <AbsoluteFill
      style={{
        backgroundColor: base,
        backgroundImage: mesh,
        pointerEvents: 'none',
      }}
    />
  );
};

// Authentic Apple Liquid Glass / macOS frosted glass container:
// translucent frosted blur, crisp white top specular rim, and soft elevation shadow.
export const GlassCard = ({
  children,
  dark = false,
  radius = 28,
  style,
}: {
  children: ReactNode;
  dark?: boolean;
  radius?: number;
  style?: CSSProperties;
}) => (
  <div
    style={{
      position: 'relative',
      borderRadius: radius,
      overflow: 'hidden',
      backgroundColor: dark ? 'rgba(24, 28, 38, 0.72)' : 'rgba(255, 255, 255, 0.74)',
      backdropFilter: 'blur(28px) saturate(180%)',
      WebkitBackdropFilter: 'blur(28px) saturate(180%)',
      border: dark ? '1px solid rgba(255, 255, 255, 0.14)' : '1px solid rgba(255, 255, 255, 0.88)',
      boxShadow: dark
        ? 'inset 0 1px 0 rgba(255, 255, 255, 0.16), 0 36px 90px rgba(0, 0, 0, 0.45), 0 8px 24px rgba(0, 0, 0, 0.25)'
        : 'inset 0 1.5px 1px rgba(255, 255, 255, 0.96), inset 0 -1px 1px rgba(15, 23, 42, 0.04), 0 32px 80px rgba(15, 23, 42, 0.09), 0 6px 20px rgba(15, 23, 42, 0.04)',
      ...style,
    }}
  >
    {/* Whisper-soft top glass reflection sheen */}
    <div
      style={{
        position: 'absolute',
        inset: 0,
        background: dark
          ? 'linear-gradient(155deg, rgba(255, 255, 255, 0.08) 0%, transparent 42%)'
          : 'linear-gradient(155deg, rgba(255, 255, 255, 0.55) 0%, rgba(255, 255, 255, 0.0) 44%)',
        pointerEvents: 'none',
      }}
    />
    {children}
  </div>
);
