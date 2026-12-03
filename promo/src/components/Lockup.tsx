import type { ReactNode } from 'react';
import { Img, useCurrentFrame, useVideoConfig } from 'remotion';
// Reuses the website's icon so the app artwork lives in one place.
import icon from '../../../web/public/zshell-icon.png';
import { PRODUCT } from '../data/product';
import { pop, SPRING, waterfallArrival } from '../lib/motion';
import { alpha, color } from '../theme';
import { LightSweep } from './MotionPrimitives';

// Gradient text needs a transparent fill, so the wordmark cannot use `color`.
const WORDMARK = {
  color: 'transparent',
  backgroundImage: `linear-gradient(95deg, ${color.blue}, ${color.violet} 48%, ${color.pink})`,
  backgroundClip: 'text',
  WebkitBackgroundClip: 'text',
  // The tight tracking would otherwise clip the last glyph out of the painted box.
  paddingRight: 8,
} as const;

const rise = (progress: number, distance = 26) => ({
  opacity: Math.min(1, progress * 1.5),
  transform: `translateY(${(1 - progress) * distance}px)`,
});

const TAGLINE_WORDS = PRODUCT.tagline.en.split(' ');

export const Lockup = ({ at, scale = 1, children }: { at: number; scale?: number; children?: ReactNode }) => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const mark = pop(frame, fps, at, SPRING.bouncy);
  const name = pop(frame, fps, at + 8, SPRING.smooth);
  const eyebrow = pop(frame, fps, at + 30, SPRING.smooth);

  return (
    <div className="font-sans" style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', transform: `scale(${scale})` }}>
      <div style={{ position: 'relative', display: 'flex', alignItems: 'center', gap: 30, padding: '4px 12px' }}>
        <Img
          src={icon}
          style={{
            width: 124,
            height: 124,
            opacity: Math.min(1, mark * 1.5),
            transform: `scale(${0.64 + mark * 0.36})`,
            filter: `drop-shadow(0 ${14 * mark}px ${32 * mark}px ${alpha(color.violet, 32)})`,
          }}
        />
        <div style={{ fontSize: 132, fontWeight: 700, letterSpacing: -5, lineHeight: 1, ...WORDMARK, ...rise(name) }}>
          {PRODUCT.name}
        </div>
        <LightSweep frame={frame} from={at + 24} to={at + 72} color="rgba(255, 255, 255, 0.7)" width={180} opacity={0.85} />
      </div>

      {/* Waterfall arrival cascade across the tagline words */}
      <div style={{ marginTop: 32, display: 'flex', gap: 13, fontSize: 46, fontWeight: 550, letterSpacing: -1, color: color.fg, overflow: 'hidden', paddingBottom: 4 }}>
        {TAGLINE_WORDS.map((word, index) => {
          const arrival = waterfallArrival(frame, at + 16, index, index === 0 ? 'heavy' : 'normal');
          return (
            <span
              key={word}
              style={{
                display: 'inline-block',
                opacity: arrival.opacity,
                transform: `translateY(${arrival.y}px)`,
              }}
            >
              {word}
            </span>
          );
        })}
      </div>

      <div
        className="font-mono"
        style={{ marginTop: 18, display: 'flex', alignItems: 'center', gap: 16, fontSize: 21, color: color.muted, ...rise(eyebrow, 14) }}
      >
        <span style={{ color: color.cyan, fontWeight: 600 }}>{PRODUCT.eyebrow.en}</span>
        <span style={{ width: 5, height: 5, borderRadius: 999, backgroundColor: color.faint }} />
        <span className="font-sans" style={{ letterSpacing: 2 }}>{PRODUCT.eyebrow.zh}</span>
      </div>
      {children}
    </div>
  );
};
