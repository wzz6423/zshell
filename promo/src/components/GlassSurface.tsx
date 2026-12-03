import type { CSSProperties, ReactNode } from 'react';
import { AbsoluteFill } from 'remotion';

export type SilkTone = 'pearl' | 'mist' | 'lilac' | 'mint' | 'graphite';

const SILK_GRADIENTS: Record<SilkTone, { base: string; mesh: string }> = {
  pearl: {
    base: '#edf1f8',
    mesh: 'radial-gradient(ellipse 92% 76% at 14% 8%, rgba(147, 197, 253, 0.44), transparent 60%), radial-gradient(ellipse 84% 72% at 88% 16%, rgba(196, 181, 253, 0.36), transparent 58%), radial-gradient(ellipse 90% 70% at 50% 98%, rgba(255, 255, 255, 0.92), transparent 64%)',
  },
  mist: {
    base: '#e9f0fa',
    mesh: 'radial-gradient(ellipse 95% 80% at 18% 12%, rgba(125, 211, 252, 0.46), transparent 58%), radial-gradient(ellipse 86% 74% at 86% 84%, rgba(165, 180, 252, 0.42), transparent 60%), radial-gradient(ellipse 70% 55% at 50% 50%, rgba(255, 255, 255, 0.55), transparent 72%)',
  },
  lilac: {
    base: '#efeef9',
    mesh: 'radial-gradient(ellipse 92% 78% at 16% 18%, rgba(196, 181, 253, 0.50), transparent 58%), radial-gradient(ellipse 85% 75% at 86% 80%, rgba(244, 184, 219, 0.36), transparent 60%)',
  },
  mint: {
    base: '#e8f6f0',
    mesh: 'radial-gradient(ellipse 92% 76% at 20% 14%, rgba(110, 231, 183, 0.44), transparent 58%), radial-gradient(ellipse 85% 75% at 84% 86%, rgba(147, 197, 253, 0.40), transparent 60%)',
  },
  // Restrained Apple Space Black graphite — architectural depth, zero neon.
  graphite: {
    base: '#0e1117',
    mesh: 'radial-gradient(ellipse 90% 68% at 50% 0%, rgba(148, 163, 184, 0.16), transparent 64%), radial-gradient(ellipse 75% 60% at 84% 96%, rgba(56, 189, 248, 0.10), transparent 62%), radial-gradient(ellipse 65% 50% at 14% 88%, rgba(139, 92, 246, 0.09), transparent 60%)',
  },
};

// Full-bleed seamless silk studio backdrop — opaque stage ground prevents white-flash seams.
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

// Authentic macOS frosted glass surface with crisp top specular rim and multi-stage elevation shadow.
// Avoids CSS backdrop-filter, which causes non-deterministic Skia GPU tile drops in headless Chromium renders.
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
      backgroundColor: dark ? 'rgba(20, 24, 34, 0.90)' : 'rgba(255, 255, 255, 0.90)',
      border: dark ? '1px solid rgba(255, 255, 255, 0.15)' : '1px solid rgba(255, 255, 255, 0.95)',
      boxShadow: dark
        ? 'inset 0 1px 0 rgba(255, 255, 255, 0.18), 0 38px 95px rgba(0, 0, 0, 0.52), 0 8px 24px rgba(0, 0, 0, 0.30)'
        : 'inset 0 1.5px 1px rgba(255, 255, 255, 0.98), inset 0 -1px 1px rgba(15, 23, 42, 0.05), 0 34px 86px rgba(15, 23, 42, 0.12), 0 8px 24px rgba(15, 23, 42, 0.06)',
      ...style,
    }}
  >
    {/* Whisper-soft top glass reflection sheen */}
    <div
      style={{
        position: 'absolute',
        inset: 0,
        background: dark
          ? 'linear-gradient(155deg, rgba(255, 255, 255, 0.09) 0%, transparent 44%)'
          : 'linear-gradient(155deg, rgba(255, 255, 255, 0.62) 0%, rgba(255, 255, 255, 0.0) 46%)',
        pointerEvents: 'none',
      }}
    />
    {children}
  </div>
);
