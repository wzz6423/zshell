import { AbsoluteFill, useCurrentFrame, useVideoConfig } from 'remotion';
import { SceneLabel } from '../../components/Hud';
import { ramp } from '../../lib/motion';
import { alpha, color } from '../../theme';
import { ActAgents } from './ActAgents';
import { ActBuildBrowser } from './ActBuildBrowser';
import { ActShipCraft } from './ActShipCraft';
import { ActWorkspace } from './ActWorkspace';
import { ACT_SECONDS, CATALOG_SECONDS } from './timing';

const ACTS = [
  { id: 'workspace', index: '04', en: 'Workspace & terminal', zh: '工作空间与终端', nav: '工作空间', Body: ActWorkspace },
  { id: 'browser', index: '05', en: 'Files, preview & browser', zh: '编码、预览与浏览器', nav: '文件与浏览器', Body: ActBuildBrowser },
  { id: 'agents', index: '06', en: 'AI collaboration', zh: 'AI 协同与分叉', nav: 'AI 协同', Body: ActAgents },
  { id: 'ship', index: '07', en: 'Diff, ship & craft', zh: '审查交付与定制', nav: '审查与定制', Body: ActShipCraft },
] as const;

export const FeatureCatalog = () => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const totalFrames = Math.round(CATALOG_SECONDS * fps);
  const actFrames = Math.round(ACT_SECONDS * fps);

  const actIndex = Math.min(ACTS.length - 1, Math.floor(frame / actFrames));
  const act = ACTS[actIndex];
  const local = frame - actIndex * actFrames;
  const Body = act.Body;

  // Smooth scene boundaries into UnderTheHood and out to BentoGrid.
  const sceneOpacity = Math.min(
    ramp(frame, [0, 18]),
    ramp(frame, [totalFrames - 18, totalFrames], [1, 0]),
  );

  // Clean crossfade at each act boundary without rigid slide-deck resets.
  const actEnter = actIndex === 0 ? 1 : ramp(local, [0, 16]);
  const actExit = actIndex === ACTS.length - 1 ? 1 : ramp(local, [actFrames - 16, actFrames], [1, 0]);
  const actOpacity = sceneOpacity * Math.min(actEnter, actExit);

  return (
    <AbsoluteFill style={{ opacity: sceneOpacity }}>
      <SceneLabel index={act.index} en={act.en} zh={act.zh} opacity={actOpacity} />

      <AbsoluteFill style={{ opacity: Math.min(actEnter, actExit) }}>
        <Body frame={local} fps={fps} />
      </AbsoluteFill>

      {/* Minimal 4-act cinematic chapter bar at the bottom edge */}
      <div
        className="font-sans"
        style={{
          position: 'absolute',
          left: 360,
          right: 360,
          bottom: 28,
          display: 'flex',
          gap: 20,
          alignItems: 'center',
          opacity: sceneOpacity * 0.9,
        }}
      >
        {ACTS.map((item, index) => (
          <div key={item.id} style={{ flex: 1, minWidth: 0 }}>
            <div style={{ height: 3, backgroundColor: alpha(color.fg, 9), borderRadius: 999, overflow: 'hidden' }}>
              <div
                style={{
                  width: `${index < actIndex ? 100 : index === actIndex ? Math.min(100, (local / actFrames) * 100) : 0}%`,
                  height: '100%',
                  backgroundColor: color.cyan,
                  borderRadius: 999,
                }}
              />
            </div>
            <div
              style={{
                marginTop: 7,
                fontSize: 14,
                fontWeight: index === actIndex ? 600 : 400,
                color: index === actIndex ? color.fg : color.faint,
                textAlign: 'center',
                whiteSpace: 'nowrap',
              }}
            >
              {item.nav}
            </div>
          </div>
        ))}
      </div>
    </AbsoluteFill>
  );
};
