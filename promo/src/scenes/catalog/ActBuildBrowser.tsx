import { AbsoluteFill, Img } from 'remotion';
import icon from '../../../../web/public/zshell-icon.png';
import { Chip, HudBubble } from '../../components/Hud';
import { FolderIcon, GlobeIcon, SearchIcon } from '../../components/Icons';
import { during, linear, mix, pop, ramp, SPRING } from '../../lib/motion';
import { typedLength } from '../../lib/typing';
import { alpha, color } from '../../theme';
import { Action, Badge, Code, Done, ListRow, Overlay, Panel, Shell, Terminal, revealAt } from './Frame';

type ActProps = { frame: number; fps: number };

const WebAppMock = ({
  query = '',
  result = false,
  remote = false,
  adBlocked = false,
}: {
  query?: string;
  result?: boolean;
  remote?: boolean;
  adBlocked?: boolean;
}) => (
  <div className="font-sans" style={{ height: '100%', padding: 22, boxSizing: 'border-box', backgroundColor: color.surface }}>
    <div style={{ display: 'flex', alignItems: 'center', gap: 10, marginBottom: 14 }}>
      <div style={{ width: 28, height: 28, borderRadius: 8, backgroundColor: color.blue, color: 'white', display: 'grid', placeItems: 'center', fontSize: 17, fontWeight: 750 }}>
        A
      </div>
      <span style={{ fontSize: 21, fontWeight: 650, color: color.fg }}>Atlas</span>
      {adBlocked ? (
        <Badge tone="green" style={{ marginLeft: 'auto', fontSize: 13, padding: '3px 9px' }}>EasyList · Ad hidden</Badge>
      ) : (
        <span style={{ marginLeft: 'auto', color: color.muted, fontSize: 15 }}>Projects · Docs</span>
      )}
    </div>
    <div style={{ fontSize: 28, letterSpacing: -0.8, fontWeight: 700, color: color.fg, marginBottom: 5 }}>
      {result ? 'Workspace ready.' : 'Your next workspace.'}
    </div>
    <div style={{ fontSize: 17, color: color.muted, marginBottom: 14 }}>
      {remote ? 'Running on lab — SSH port forwarding' : 'Running on localhost:3000'}
    </div>
    <div
      style={{
        display: 'flex',
        alignItems: 'center',
        gap: 10,
        padding: '11px 14px',
        borderRadius: 10,
        border: `1.5px solid ${query ? color.cyan : color.lineStrong}`,
        backgroundColor: query ? alpha(color.cyan, 5) : 'transparent',
        fontSize: 19,
      }}
    >
      <SearchIcon size={18} color={query ? color.cyan : color.muted} />
      <span style={{ color: query ? color.fg : color.faint }}>{query || 'Find a project'}</span>
      <span style={{ marginLeft: 'auto', fontSize: 16, fontWeight: 600, color: color.blue }}>Search</span>
    </div>
    <div style={{ marginTop: 14, display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
      {(result ? ['terminal-workspace', 'terminal-docs'] : ['Design system', 'API service']).map((name, index) => (
        <Panel key={name} style={{ padding: 14 }}>
          <div style={{ height: 6, width: 42, backgroundColor: index ? color.violet : color.cyan, borderRadius: 8, marginBottom: 10 }} />
          <div style={{ fontSize: 18, fontWeight: 600, color: color.fg, marginBottom: 4 }}>{name}</div>
          <div style={{ color: color.muted, fontSize: 15 }}>{result ? 'Matching project' : 'Updated just now'}</div>
        </Panel>
      ))}
    </div>
  </div>
);

// Act 2 (15–30s / 900 frames): Edit, Preview & Browser — parallax dual stage
// transitioning into a live synchronized Agent-drives-Browser showpiece.
export const ActBuildBrowser = ({ frame, fps }: ActProps) => {
  const titleIn = pop(frame, fps, 4, SPRING.snappy);
  const titleOut = ramp(frame, [72, 94], [1, 0]);
  const titleOpacity = Math.min(1, titleIn * 1.4) * titleOut;

  // Stage 1 (90–456f): Depth-layered Files/Editor/Preview + Live Browser
  const stageIn = pop(frame, fps, 82, SPRING.camera);
  const splitMode = pop(frame, fps, 456, SPRING.camera); // 0 = dual showcase, 1 = Agent+Browser sync

  // Left card: Finder drag import + preview mode morph (code -> markdown -> image)
  const dragArc = ramp(frame, [118, 174]);
  const dragVisible = revealAt(frame, fps, 114) * (1 - revealAt(frame, fps, 182));
  const imported = revealAt(frame, fps, 178);
  const editorMode = frame < 246 ? 'code' : frame < 342 ? 'markdown' : 'image';

  // Right card: Browser SSH port forward + ad blocking
  const remoteForward = frame >= 260 && frame < 456;
  const adBlocked = frame >= 332;

  // Stage 2 (456–900f): Synchronized Agent + Browser Automation
  const autoFrame = Math.max(0, frame - 468);
  const queryTyped = 'terminal'.slice(0, typedLength('terminal', autoFrame, 96, 152));
  const clickedSubmit = autoFrame >= 196;
  const shutterFlash = during(autoFrame, 266, 294, 6);
  const captured = revealAt(autoFrame, fps, 276);
  const stateSaved = revealAt(autoFrame, fps, 344);

  const automationLines = [
    { at: 12, text: 'zshell +browser navigate http://localhost:3000 --wait', kind: 'cmd' },
    { at: 44, text: '→ loaded Atlas · textbox #search · button #submit', kind: 'out' },
    { at: 86, text: "zshell +browser fill --selector '#search' --text 'terminal'", kind: 'cmd' },
    { at: 174, text: "zshell +browser click --selector '#submit'", kind: 'cmd' },
    { at: 204, text: '→ 2 matching projects · focus stayed in terminal', kind: 'out' },
    { at: 244, text: 'zshell +browser screenshot --output /tmp/page.png', kind: 'cmd' },
    { at: 274, text: '→ viewport PNG captured (1920×1080)', kind: 'out' },
    { at: 320, text: 'zshell +browser state save --output /tmp/login.json', kind: 'cmd' },
    { at: 348, text: '→ cookies & localStorage persisted', kind: 'out' },
  ] as const;

  return (
    <AbsoluteFill>
      {/* Kinetic Opener Beat */}
      {titleOpacity > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: titleOpacity,
            transform: `translateX(${(1 - titleIn) * 60 - (1 - titleOut) * 40}px)`,
            pointerEvents: 'none',
            zIndex: 10,
          }}
        >
          <div style={{ textAlign: 'center', maxWidth: 1240 }}>
            <div className="font-sans" style={{ fontSize: 78, fontWeight: 750, letterSpacing: -2.2, lineHeight: 1.08, color: color.fg }}>
              Files, preview &amp; browser. <span style={{ color: color.violet }}>All live.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: color.muted, letterSpacing: 1.2 }}>
              代码编辑、文档预览与内置浏览器，智能体可直接协同操作
            </div>
            <div style={{ marginTop: 34, display: 'flex', justifyContent: 'center', gap: 14 }}>
              {['Fuzzy Search ⌘P', 'Markdown & Image', 'SSH Port Forward', '+browser Automation'].map((tag, index) => (
                <Chip key={tag} tone={index % 2 === 0 ? 'violet' : 'cyan'} opacity={linear(frame, [16 + index * 6, 28 + index * 6])}>
                  {tag}
                </Chip>
              ))}
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Dual Depth-Layered Stage */}
      <AbsoluteFill
        style={{
          padding: '122px 76px 86px',
          opacity: ramp(frame, [80, 108]),
          perspective: 2400,
        }}
      >
        <div
          style={{
            height: '100%',
            display: 'grid',
            gridTemplateColumns: `${mix(1.06, 1.08, splitMode)}fr ${mix(0.94, 0.92, splitMode)}fr`,
            gap: 28,
            alignItems: 'stretch',
          }}
        >
          {/* Left Panel: Morphs from Files/Editor/Preview -> Agent Browser Automation Terminal */}
          <div
            style={{
              height: '100%',
              position: 'relative',
              transform: `translateY(${(1 - stageIn) * 34}px) rotateY(${mix(4, 0, splitMode)}deg)`,
            }}
          >
            {splitMode < 0.5 ? (
              <Shell
                title="atlas — Files, Search & Live Preview"
                toolbar={
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Badge active={editorMode === 'code'}>src/session.ts</Badge>
                    <Badge active={editorMode === 'markdown'} tone="violet">README.md · Preview</Badge>
                    <Badge active={editorMode === 'image'} tone="cyan">Image ≤ 64 MiB</Badge>
                    <Badge active={false} style={{ marginLeft: 'auto' }}>Draft Recovery · SSH Edit</Badge>
                  </div>
                }
              >
                <div style={{ display: 'grid', gridTemplateColumns: '248px 1fr', height: '100%', position: 'relative' }}>
                  <div style={{ padding: 14, borderRight: `1px solid ${color.line}` }}>
                    <ListRow style={{ padding: '7px 10px', fontSize: 17 }}><FolderIcon size={17} color={color.blue} /> src</ListRow>
                    <ListRow active={editorMode === 'code'} indent={14} style={{ padding: '7px 10px', fontSize: 17 }} trailing={<span style={{ color: color.amber, fontSize: 14 }}>M</span>}>
                      session.ts
                    </ListRow>
                    <ListRow style={{ padding: '7px 10px', fontSize: 17 }} active={dragVisible > 0.2 || imported > 0.3}>
                      <FolderIcon size={17} color={color.blue} /> assets
                    </ListRow>
                    <div style={{ maxHeight: `${imported * 42}px`, opacity: imported, overflow: 'hidden' }}>
                      <ListRow indent={14} active style={{ padding: '7px 10px', fontSize: 16 }} trailing={<span style={{ color: color.green, fontSize: 13 }}>A</span>}>
                        zshell-icon.png
                      </ListRow>
                    </div>
                    <ListRow active={editorMode === 'markdown'} style={{ padding: '7px 10px', fontSize: 17 }}>README.md</ListRow>
                    <div style={{ marginTop: 18 }}>
                      <Done progress={imported} style={{ fontSize: 13, padding: '4px 9px' }}>Finder import copied</Done>
                    </div>
                  </div>

                  <div style={{ padding: 20, display: 'flex', flexDirection: 'column', height: '100%', boxSizing: 'border-box' }}>
                    {editorMode === 'code' ? (
                      <>
                        <div style={{ display: 'flex', alignItems: 'center', gap: 10, padding: '10px 14px', borderRadius: 10, border: `1px solid ${color.blue}`, marginBottom: 14, fontSize: 18 }}>
                          <SearchIcon size={18} color={color.blue} />
                          <span className="font-mono">restoreScrollback</span>
                          <Badge style={{ marginLeft: 'auto', fontSize: 14, padding: '2px 9px' }}>:43 · atlas</Badge>
                        </div>
                        <Panel title="src/session.ts · syntax highlight & conflict guard" style={{ flex: 1 }}>
                          <Code
                            lines={[
                              'export function reconnect(pane: Pane) {',
                              '  const state = captureCursor(pane);',
                              '  restoreScrollback(state);',
                              '  return attachTerminal(pane);',
                              '}',
                            ]}
                            frame={Math.max(0, frame - 100)}
                            style={{ fontSize: 18 }}
                          />
                        </Panel>
                      </>
                    ) : editorMode === 'markdown' ? (
                      <div style={{ padding: 14, opacity: linear(frame, [246, 264]) }}>
                        <div style={{ display: 'flex', alignItems: 'center', gap: 18 }}>
                          <Img src={icon} style={{ width: 82, height: 82 }} />
                          <div>
                            <div style={{ fontSize: 30, fontWeight: 700, color: color.fg }}>Atlas workspace</div>
                            <div style={{ fontSize: 18, color: color.muted }}>Terminal, files, diffs &amp; browser in one window.</div>
                          </div>
                        </div>
                        <div style={{ marginTop: 22, fontSize: 19, lineHeight: 1.85, color: color.fg }}>
                          • Rendered Markdown preserves edits &amp; undo history<br />
                          • Auto draft recovery &amp; remote <span className="font-mono">.zshell-trash</span>
                        </div>
                        <div style={{ marginTop: 18 }}>
                          <Done>Markdown Preview · edits preserved</Done>
                        </div>
                      </div>
                    ) : (
                      <div
                        style={{
                          flex: 1,
                          borderRadius: 12,
                          backgroundColor: alpha(color.raised, 60),
                          display: 'flex',
                          flexDirection: 'column',
                          alignItems: 'center',
                          justifyContent: 'center',
                          gap: 16,
                          opacity: linear(frame, [342, 360]),
                        }}
                      >
                        <Img src={icon} style={{ width: 190, height: 190, transform: `scale(${0.9 + 0.1 * ramp(frame, [342, 382])})` }} />
                        <Badge tone="cyan">Direct PNG / HEIC / WebP preview · Quick Look</Badge>
                      </div>
                    )}
                  </div>

                  {/* Flying Finder Drag Card */}
                  <Overlay
                    progress={dragVisible}
                    style={{
                      position: 'absolute',
                      left: mix(540, 128, dragArc),
                      top: mix(320, 118, dragArc) - Math.sin(dragArc * Math.PI) * 70,
                      width: 220,
                      zIndex: 6,
                    }}
                  >
                    <Panel style={{ padding: 12, boxShadow: `0 22px 48px ${alpha(color.shadow, 22)}` }}>
                      <div style={{ fontSize: 13, color: color.muted }}>Finder drag import</div>
                      <div style={{ fontSize: 17, fontWeight: 600, marginTop: 2 }}>zshell-icon.png</div>
                      <div style={{ marginTop: 6 }}><Badge style={{ fontSize: 13, padding: '2px 8px' }}>+ Copy to assets</Badge></div>
                    </Panel>
                  </Overlay>
                </div>
              </Shell>
            ) : (
              <Shell
                title="atlas — Agent + Browser Automation"
                toolbar={
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Badge active tone="cyan">+browser CLI</Badge>
                    <Badge active={clickedSubmit} tone="violet">Inspect · Fill · Click</Badge>
                    <Badge active={captured > 0.3} tone="green">Screenshot · State</Badge>
                  </div>
                }
              >
                <Terminal frame={frame} directory="~/src/atlas" branch="feat/reconnect" fontSize={19} command="">
                  {automationLines
                    .filter((line) => autoFrame >= line.at)
                    .map((line) => (
                      <div
                        key={line.text}
                        style={{
                          marginBottom: 9,
                          color: line.kind === 'out' ? color.green : color.fg,
                          opacity: linear(autoFrame, [line.at, line.at + 8]),
                          overflowWrap: 'anywhere',
                        }}
                      >
                        {line.kind === 'cmd' ? <span style={{ color: color.cyan }}>› </span> : null}
                        {line.text}
                      </div>
                    ))}
                </Terminal>
              </Shell>
            )}
          </div>

          {/* Right Panel: Built-in Project Browser responding live */}
          <div
            style={{
              height: '100%',
              position: 'relative',
              transform: `translateY(${(1 - stageIn) * 44}px) rotateY(${mix(-4, 0, splitMode)}deg)`,
            }}
          >
            <Shell
              title={remoteForward ? 'lab — SSH · Browser Pane' : 'atlas · Project Browser'}
              toolbar={
                <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                  <Action style={{ padding: '5px 10px', fontSize: 14 }}>←</Action>
                  <Action style={{ padding: '5px 10px', fontSize: 14 }}>↻</Action>
                  <div className="font-mono" style={{ flex: 1, minWidth: 0, border: `1px solid ${color.lineStrong}`, padding: '7px 12px', borderRadius: 8, fontSize: 16, display: 'flex', alignItems: 'center', gap: 8 }}>
                    <GlobeIcon size={17} color={remoteForward ? color.green : color.blue} />
                    <span>http://localhost:3000</span>
                  </div>
                  <Badge tone={remoteForward ? 'green' : 'blue'} style={{ fontSize: 13, padding: '4px 9px' }}>
                    {remoteForward ? 'SSH Forward' : 'Chrome Import'}
                  </Badge>
                </div>
              }
            >
              <div style={{ position: 'relative', height: '100%' }}>
                <WebAppMock
                  query={splitMode >= 0.5 ? queryTyped : ''}
                  result={splitMode >= 0.5 && clickedSubmit}
                  remote={remoteForward}
                  adBlocked={adBlocked}
                />

                {/* Viewport Capture Frame + Flash */}
                {captured > 0.02 ? (
                  <div
                    style={{
                      position: 'absolute',
                      inset: 14,
                      borderRadius: 12,
                      border: `2.5px solid ${color.cyan}`,
                      backgroundColor: alpha(color.cyan, shutterFlash * 18),
                      boxShadow: `inset 0 0 ${40 * shutterFlash}px ${alpha(color.cyan, 45)}`,
                      opacity: captured,
                      pointerEvents: 'none',
                    }}
                  >
                    <div style={{ position: 'absolute', bottom: 14, right: 14, display: 'flex', gap: 10 }}>
                      <Done progress={captured}>Viewport captured</Done>
                      {stateSaved > 0.05 ? <Done progress={stateSaved}>Login state saved</Done> : null}
                    </div>
                  </div>
                ) : null}
              </div>
            </Shell>
          </div>
        </div>
      </AbsoluteFill>

      {/* Kinetic HUD Callouts */}
      <HudBubble
        en="SSH port forwarding + Ad blocking"
        zh="远程端口转发 · 原生内容拦截与扩展"
        tone="green"
        stem="right"
        progress={during(frame, 268, 424, 14)}
        style={{ right: 106, top: 248 }}
      />
      <HudBubble
        en="Focus stays in your terminal"
        zh="智能体驱动网页测试，不抢终端焦点"
        tone="cyan"
        progress={during(frame, 668, 864, 14)}
        style={{ left: 108, bottom: 112 }}
      />
    </AbsoluteFill>
  );
};
