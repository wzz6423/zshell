import type { CSSProperties, ReactNode } from 'react';
import { TOKEN_COLOR, type Token } from '../lib/highlight';
import { alpha, color, type Tone } from '../theme';

export const SceneLabel = ({ index, en, zh, opacity }: { index: string; en: string; zh: string; opacity: number }) => (
  <div
    className="font-mono"
    style={{
      position: 'absolute',
      left: 72,
      top: 52,
      display: 'flex',
      alignItems: 'center',
      gap: 14,
      fontSize: 17,
      letterSpacing: 1.5,
      opacity,
    }}
  >
    <span style={{ color: color.blue, fontWeight: 700 }}>{index}</span>
    <span style={{ width: 28, height: 1, backgroundColor: color.lineStrong }} />
    <span style={{ color: color.fg, fontWeight: 600 }}>{en.toUpperCase()}</span>
    <span className="font-sans" style={{ color: color.muted, letterSpacing: 2 }}>{zh}</span>
  </div>
);

export const Keycap = ({ children, tone = 'blue', pressed = 0, size = 15 }: { children: ReactNode; tone?: Tone; pressed?: number; size?: number }) => (
  <span
    className="font-mono"
    style={{
      display: 'inline-flex',
      alignItems: 'center',
      justifyContent: 'center',
      gap: 6,
      padding: `${size * 0.35}px ${size * 0.72}px`,
      borderRadius: size * 0.5,
      fontSize: size,
      fontWeight: 600,
      color: pressed > 0.5 ? '#ffffff' : color.fg,
      backgroundColor: pressed > 0.5 ? color[tone] : 'rgba(255, 255, 255, 0.85)',
      border: `1px solid ${alpha(pressed > 0 ? color[tone] : color.fg, pressed > 0 ? 65 : 14)}`,
      boxShadow: `0 ${3 * (1 - pressed)}px 0 ${alpha(color.shadow, 12)}, 0 4px ${18 * pressed}px ${alpha(color[tone], 34)}`,
      transform: `translateY(${3 * pressed}px)`,
    }}
  >
    {children}
  </span>
);

type CodeSliceProps = {
  title: string;
  lines: Token[][];
  // Lines beyond this count are not drawn yet; fractions fade the next one in.
  reveal?: number;
  focusLine?: number;
  focus?: number;
  fontSize?: number;
  style?: CSSProperties;
};

export const CodeSlice = ({ title, lines, reveal = lines.length, focusLine, focus = 0, fontSize = 19, style }: CodeSliceProps) => (
  <div
    style={{
      borderRadius: 16,
      overflow: 'hidden',
      backgroundColor: 'rgba(255, 255, 255, 0.90)',
      backdropFilter: 'blur(20px) saturate(180%)',
      WebkitBackdropFilter: 'blur(20px) saturate(180%)',
      border: `1px solid rgba(255, 255, 255, 0.95)`,
      boxShadow: `0 28px 72px ${alpha(color.shadow, 12)}, inset 0 1px 0 rgba(255, 255, 255, 0.98)`,
      ...style,
    }}
  >
    <div
      className="font-mono"
      style={{ padding: '11px 18px', fontSize: 14, color: color.muted, borderBottom: `1px solid ${color.line}`, backgroundColor: alpha(color.raised, 80) }}
    >
      {title}
    </div>
    <div className="font-mono" style={{ padding: '14px 0', fontSize, lineHeight: 1.75 }}>
      {lines.map((tokens, index) => {
        const focused = index === focusLine;
        return (
          <div
            key={index}
            style={{
              display: 'flex',
              padding: '0 18px',
              whiteSpace: 'pre',
              opacity: Math.max(0, Math.min(1, reveal - index)),
              backgroundColor: focused ? alpha(color.amber, 13 * focus) : 'transparent',
              boxShadow: focused ? `inset 3px 0 0 ${alpha(color.amber, 100 * focus)}` : undefined,
            }}
          >
            <span style={{ width: 34, color: color.faint, flexShrink: 0 }}>{index + 1}</span>
            <span>
              {tokens.map((token, tokenIndex) => (
                <span key={tokenIndex} style={{ color: TOKEN_COLOR[token.kind] }}>{token.text}</span>
              ))}
            </span>
          </div>
        );
      })}
    </div>
  </div>
);

type MeterProps = { label: string; zh: string; value: number; unit: string; tone: Tone; progress: number };

// The bar fills to its documented cap: these are limits, not measurements.
export const Meter = ({ label, zh, value, unit, tone, progress }: MeterProps) => (
  <div style={{ opacity: Math.min(1, progress * 3) }}>
    <div style={{ display: 'flex', alignItems: 'baseline', justifyContent: 'space-between' }}>
      <span className="font-sans" style={{ fontSize: 18, color: color.fg }}>
        {label}
        <span style={{ marginLeft: 10, fontSize: 15, color: color.muted }}>{zh}</span>
      </span>
      <span className="font-mono" style={{ fontSize: 22, fontWeight: 700, color: color[tone] }}>
        {Math.round(value * progress).toLocaleString('en-US')}
        <span style={{ marginLeft: 6, fontSize: 13, fontWeight: 500, color: color.muted }}>{unit}</span>
      </span>
    </div>
    <div style={{ marginTop: 8, height: 6, borderRadius: 999, backgroundColor: alpha(color.fg, 8), overflow: 'hidden' }}>
      <div
        style={{
          width: `${progress * 100}%`,
          height: '100%',
          borderRadius: 999,
          background: `linear-gradient(90deg, ${alpha(color[tone], 45)}, ${color[tone]})`,
        }}
      />
    </div>
  </div>
);

export const Chip = ({ children, tone, opacity = 1 }: { children: ReactNode; tone?: Tone; opacity?: number }) => (
  <span
    className="font-mono"
    style={{
      display: 'inline-flex',
      alignItems: 'center',
      gap: 7,
      padding: '6px 13px',
      borderRadius: 999,
      fontSize: 15.5,
      fontWeight: 550,
      color: tone ? color[tone] : color.fg,
      backgroundColor: alpha(tone ? color[tone] : color.fg, tone ? 10 : 5),
      border: `1px solid ${alpha(tone ? color[tone] : color.fg, tone ? 32 : 13)}`,
      opacity,
    }}
  >
    {children}
  </span>
);
