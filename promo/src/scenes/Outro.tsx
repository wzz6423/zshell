import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { Keycap } from '../components/Hud';
import { ReturnIcon } from '../components/Icons';
import { Lockup } from '../components/Lockup';
import { BorderBeam } from '../components/MotionPrimitives';
import { PromptLine } from '../components/Terminal';
import { PRODUCT } from '../data/product';
import { cutCurveIn, during, mix, nudgeCurve, pop, ramp, SPRING, zoomSeamIn } from '../lib/motion';
import { alpha, color } from '../theme';
import { SCENES } from '../timeline';

const TYPE = [26, 110] as const;
const ENTER_AT = 126;
const LOCKUP_AT = 166;

export const Outro = () => {
  const rawFrame = useCurrentFrame();
  const tempo = 420 / SCENES.outro.duration;
  const frame = rawFrame * tempo;
  const fps = useVideoConfig().fps * tempo;

  const seamIn = cutCurveIn(rawFrame, 18, 220, -1);
  const promptIn = ramp(frame, [4, 24]);
  const press = during(frame, ENTER_AT - 5, ENTER_AT + 15, 5);
  const wave = ramp(frame, [ENTER_AT, ENTER_AT + 64]);
  const wave2 = ramp(frame, [ENTER_AT + 10, ENTER_AT + 78]);
  // Three-phase Nudge Curve smoothly docks the install bar downward without smacking to a stop.
  const lift = nudgeCurve(frame, LOCKUP_AT - 18, LOCKUP_AT + 48);
  // Inverse Zoom arrival (1.20 -> 1.0) gives the final brand lockup unmistakable keynote gravity.
  const lockupArrive = zoomSeamIn(Math.max(0, frame - LOCKUP_AT), 32, 'pull', 10);
  const details = pop(frame, fps, LOCKUP_AT + 48, SPRING.smooth);

  return (
    <AbsoluteFill
      style={{
        opacity: seamIn.opacity,
        transform: seamIn.offset !== 0 ? `translateX(${seamIn.offset}px)` : undefined,
        filter: seamIn.blur > 0.15 ? `blur(${seamIn.blur.toFixed(2)}px)` : undefined,
      }}
    >
      {/* Double concentric glass pulse rings triggered causally on Return press */}
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', pointerEvents: 'none' }}>
        <div
          style={{
            position: 'absolute',
            width: 240,
            height: 240,
            borderRadius: 999,
            border: `1.5px solid ${alpha(color.blue, 52 * (1 - wave))}`,
            opacity: frame >= ENTER_AT && wave < 1 ? 1 : 0,
            transform: `translateY(${mix(0, 326, lift)}px) scale(${0.3 + wave * 6.8})`,
          }}
        />
        <div
          style={{
            position: 'absolute',
            width: 200,
            height: 200,
            borderRadius: 999,
            border: `1.5px solid ${alpha(color.violet, 38 * (1 - wave2))}`,
            opacity: frame >= ENTER_AT + 10 && wave2 < 1 ? 1 : 0,
            transform: `translateY(${mix(0, 326, lift)}px) scale(${0.25 + wave2 * 5.2})`,
          }}
        />
      </AbsoluteFill>

      <div
        style={{
          position: 'absolute',
          left: 0,
          right: 0,
          top: 224,
          display: 'flex',
          justifyContent: 'center',
          opacity: frame >= LOCKUP_AT ? lockupArrive.opacity : 0,
          transform: frame >= LOCKUP_AT ? `scale(${lockupArrive.scale})` : undefined,
          filter: frame >= LOCKUP_AT && lockupArrive.blur > 0.15 ? `blur(${lockupArrive.blur.toFixed(2)}px)` : undefined,
        }}
      >
        <Lockup at={LOCKUP_AT / tempo}>
          <div
            className="font-mono"
            style={{
              marginTop: 44,
              display: 'flex',
              alignItems: 'center',
              gap: 18,
              fontSize: 30,
              opacity: details,
              transform: `translateY(${(1 - details) * 16}px)`,
            }}
          >
            <span style={{ color: color.fg, fontWeight: 650 }}>{PRODUCT.repo}</span>
            <span style={{ width: 5, height: 5, borderRadius: 999, backgroundColor: color.faint }} />
            <span style={{ fontSize: 22, color: color.muted }}>{PRODUCT.requirement}</span>
          </div>
        </Lockup>
      </div>

      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center' }}>
        <div
          style={{
            display: 'flex',
            alignItems: 'center',
            gap: 28,
            opacity: promptIn,
            transform: `translateY(${mix(0, 326, lift)}px) scale(${mix(1, 0.62, lift)})`,
          }}
        >
          <div
            className="font-mono"
            style={{
              position: 'relative',
              padding: '30px 44px',
              borderRadius: 24,
              fontSize: 54,
              fontWeight: 550,
              backgroundColor: 'rgba(255, 255, 255, 0.92)',
              backdropFilter: 'blur(24px) saturate(185%)',
              WebkitBackdropFilter: 'blur(24px) saturate(185%)',
              border: `1.5px solid ${alpha(color.blue, mix(20, 68, press))}`,
              boxShadow: `0 40px 100px ${alpha(color.shadow, 15)}, 0 0 ${mix(36, 96, press)}px ${alpha(color.blue, mix(8, 28, press))}`,
            }}
          >
            <PromptLine text={PRODUCT.install} frame={frame} from={TYPE[0]} to={TYPE[1]} showCursor={frame < ENTER_AT} cursorVariant="bar" />
            <BorderBeam
              id="outro-install"
              frame={rawFrame}
              radius={24}
              colorFrom="#0071e3"
              colorTo="#6d28d9"
              duration={150}
              strokeWidth={2}
              opacity={0.78}
            />
          </div>
          <Keycap pressed={press} size={34}>
            <ReturnIcon size={38} strokeWidth={2.2} />
          </Keycap>
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};
