import { AbsoluteFill } from 'remotion';
import { Chip, HudBubble, Keycap } from '../../components/Hud';
import { BellOffIcon, BookmarkIcon, FolderIcon, LockIcon, ShieldIcon, TerminalIcon } from '../../components/Icons';
import { during, linear, mix, pop, ramp, SPRING, track } from '../../lib/motion';
import { cursorOpacity, typedLength } from '../../lib/typing';
import { alpha, color } from '../../theme';
import { HEIGHT, WIDTH } from '../../timeline';
import { Action, Badge, Code, Done, ListRow, Overlay, Panel, Shell, Terminal, pressAt, revealAt } from './Frame';

type ActProps = { frame: number; fps: number };

const KINETIC_TAGS = ['Local & OpenSSH', 'Command Palette', 'Keyboard Hints', 'Secret Redaction'] as const;

// Act 1 (0–15s / 900 frames): Open & Orchestrate — dynamic camera choreography
// across local/SSH projects, live pane splits, zsh completion, keyboard hints & redaction.
export const ActWorkspace = ({ frame, fps }: ActProps) => {
  // 0–96f: Bold kinetic title card that dissolves into the live spatial workspace.
  const titleIn = pop(frame, fps, 4, SPRING.snappy);
  const titleOut = ramp(frame, [74, 98], [1, 0]);
  const titleOpacity = Math.min(1, titleIn * 1.4) * titleOut;

  // Stage enters smoothly at 76f and tilts flat from a gentle 3D angle.
  const stageIn = pop(frame, fps, 76, SPRING.camera);
  const stageTilt = 1 - stageIn;

  // Camera pushes into the active terminal pane during the second half (470–880f).
  const zoom = track(frame, fps, 1, [
    { at: 468, to: 1.24, config: SPRING.camera },
    { at: 720, to: 1.18, config: SPRING.camera },
    { at: 850, to: 1.0, config: SPRING.camera },
  ]);
  const focusX = track(frame, fps, WIDTH / 2, [
    { at: 468, to: 770, config: SPRING.camera },
    { at: 720, to: 820, config: SPRING.camera },
    { at: 850, to: WIDTH / 2, config: SPRING.camera },
  ]);
  const focusY = track(frame, fps, HEIGHT / 2, [
    { at: 468, to: 520, config: SPRING.camera },
    { at: 720, to: 600, config: SPRING.camera },
    { at: 850, to: HEIGHT / 2, config: SPRING.camera },
  ]);

  // Phase A (96–468f): Projects, SSH Config discovery, Mute, Command Palette & live Splits.
  const sshConnected = revealAt(frame, fps, 140);
  const siteMuted = revealAt(frame, fps, 190);
  const palette = revealAt(frame, fps, 214) * (1 - revealAt(frame, fps, 286));
  const paletteQuery = 'split'.slice(0, typedLength('split', frame, 224, 250));
  const splitPress = pressAt(frame, 272);
  const splitRight = revealAt(frame, fps, 286, true);
  const splitDown = revealAt(frame, fps, 344, true);
  const templateApplied = revealAt(frame, fps, 404);

  // Phase B (468–900f): Terminal craft — zsh Tab completion, Keyboard Hints & Redaction Shield.
  const typedBranch = 'git ch'.slice(0, typedLength('git ch', frame, 492, 524));
  const completionMenu = revealAt(frame, fps, 528) * (1 - revealAt(frame, fps, 588));
  const branchAccepted = frame >= 584;
  const hintsVisible = revealAt(frame, fps, 608) * (1 - revealAt(frame, fps, 710));
  const hintCopied = revealAt(frame, fps, 654);
  const secretBlockIn = revealAt(frame, fps, 706);
  const redactSweep = ramp(frame, [742, 792]);
  const redacted = frame >= 770;
  const readOnly = revealAt(frame, fps, 804);

  const leftShare = mix(1, 1.18, splitRight);

  return (
    <AbsoluteFill>
      {/* Kinetic Opener Beat */}
      {titleOpacity > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: titleOpacity,
            transform: `translateY(${(1 - titleIn) * 28 - (1 - titleOut) * 22}px) scale(${0.96 + titleIn * 0.04})`,
            pointerEvents: 'none',
            zIndex: 10,
          }}
        >
          <div style={{ textAlign: 'center', maxWidth: 1180 }}>
            <div className="font-sans" style={{ fontSize: 82, fontWeight: 750, letterSpacing: -2.4, lineHeight: 1.06, color: color.fg }}>
              One workspace. <span style={{ color: color.cyan }}>Local &amp; SSH.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: color.muted, letterSpacing: 1.2 }}>
              本地与远程，分屏、补全与安全分享一气呵成
            </div>
            <div style={{ marginTop: 34, display: 'flex', justifyContent: 'center', gap: 14 }}>
              {KINETIC_TAGS.map((tag, index) => (
                <Chip key={tag} tone={index % 2 === 0 ? 'cyan' : 'blue'} opacity={linear(frame, [16 + index * 6, 28 + index * 6])}>
                  {tag}
                </Chip>
              ))}
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Spatial Camera Workspace */}
      <AbsoluteFill
        style={{
          alignItems: 'center',
          justifyContent: 'center',
          perspective: 2600,
          opacity: ramp(frame, [76, 106]),
          transform: `translate(${(WIDTH / 2 - focusX) * zoom}px, ${(HEIGHT / 2 - focusY) * zoom}px) scale(${zoom * mix(0.92, 1, stageIn)})`,
        }}
      >
        <div
          style={{
            width: 1700,
            height: 820,
            marginTop: 22,
            transform: `rotateX(${stageTilt * 10}deg) translateY(${stageTilt * 36}px)`,
          }}
        >
          <Shell
            title="atlas — Local, OpenSSH & Terminal Craft"
            titleTrailing={
              readOnly > 0.05 ? (
                <Badge tone="amber" style={{ padding: '3px 10px', fontSize: 14, opacity: readOnly }}>
                  <LockIcon size={14} /> Read Only
                </Badge>
              ) : (
                <Badge tone="blue" style={{ padding: '3px 10px', fontSize: 14, opacity: templateApplied }}>
                  Template: Frontend
                </Badge>
              )
            }
            toolbar={
              <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                <Badge active>atlas · feat/reconnect</Badge>
                <Badge tone="violet">devbox · ~/.ssh/config</Badge>
                <Badge active={hintsVisible > 0.2} tone="amber">⌘⇧H Hints</Badge>
                <Badge active={redacted} tone="green"><ShieldIcon size={15} /> Redact</Badge>
                <span style={{ marginLeft: 'auto', display: 'flex', gap: 8 }}>
                  <Keycap size={14} pressed={pressAt(frame, 218)}>⌘P</Keycap>
                  <Keycap size={14} pressed={pressAt(frame, 530)}>Tab</Keycap>
                  <Keycap size={14} pressed={pressAt(frame, 610)}>⌘⇧H</Keycap>
                </span>
              </div>
            }
            sidebar={
              <>
                <div style={{ fontSize: 13, letterSpacing: 1, color: color.muted, padding: '4px 12px 10px' }}>PROJECTS</div>
                <ListRow active trailing={<Badge style={{ padding: '2px 8px', fontSize: 13 }}>active</Badge>}>
                  <FolderIcon size={18} color={color.blue} /> atlas
                </ListRow>
                <ListRow indent={14} style={{ fontSize: 16, padding: '7px 14px' }}>
                  <TerminalIcon size={15} color={color.muted} /> zsh
                </ListRow>
                <ListRow
                  trailing={
                    siteMuted > 0.02 ? (
                      <span style={{ color: color.amber, opacity: siteMuted, display: 'inline-flex' }}>
                        <BellOffIcon size={16} />
                      </span>
                    ) : undefined
                  }
                >
                  <FolderIcon size={18} color={color.muted} /> website
                </ListRow>
                <ListRow
                  active={sshConnected > 0.2 && frame < 240}
                  trailing={
                    sshConnected > 0.2 ? (
                      <Badge tone="green" style={{ padding: '2px 8px', fontSize: 12, opacity: sshConnected }}>SSH</Badge>
                    ) : undefined
                  }
                >
                  <FolderIcon size={18} color={sshConnected > 0.2 ? color.green : color.muted} /> devbox
                </ListRow>
                <div style={{ marginTop: 14, padding: '6px 12px', fontSize: 15, fontWeight: 600, color: color.violet }}>
                  ▾ Client work
                </div>
                <ListRow indent={12} style={{ fontSize: 16, padding: '6px 14px' }}>api · pinned</ListRow>
                <ListRow indent={12} style={{ fontSize: 16, padding: '6px 14px' }}>design-system</ListRow>

                <Overlay progress={siteMuted} style={{ marginTop: 16 }}>
                  <Badge tone="amber" style={{ fontSize: 13, padding: '5px 9px', whiteSpace: 'normal', lineHeight: 1.35 }}>
                    <BellOffIcon size={14} /> website muted · agent alerts kept
                  </Badge>
                </Overlay>
              </>
            }
          >
            <div style={{ display: 'flex', gap: 12, height: '100%', padding: 18, boxSizing: 'border-box', position: 'relative' }}>
              {/* Primary Terminal Pane */}
              <div
                style={{
                  flex: leftShare,
                  minWidth: 0,
                  borderRadius: 12,
                  overflow: 'hidden',
                  border: `2px solid ${alpha(readOnly > 0.4 ? color.amber : color.blue, mix(24, 72, splitRight))}`,
                  position: 'relative',
                }}
              >
                <Terminal
                  frame={frame}
                  directory="~/src/atlas"
                  branch={branchAccepted ? 'feat/reconnect' : 'main'}
                  fontSize={21}
                  showPrompt={false}
                >
                  {/* Prompt + Zsh Completion */}
                  <div style={{ marginBottom: 14 }}>
                    <span style={{ color: color.blue }}>› </span>
                    {frame < 486 ? (
                      <>
                        bun run dev
                        <span style={{ marginLeft: 14, color: color.green, opacity: linear(frame, [110, 128]) }}>
                          VITE ready · 180 ms
                        </span>
                      </>
                    ) : (
                      <>
                        {branchAccepted ? 'git checkout feat/reconnect' : typedBranch}
                        {!branchAccepted && completionMenu < 0.2 ? (
                          <span style={{ color: color.faint }}>eckout feat/reconnect</span>
                        ) : null}
                        <span
                          style={{
                            display: 'inline-block',
                            width: 3,
                            height: 23,
                            marginLeft: 2,
                            verticalAlign: 'text-bottom',
                            backgroundColor: color.blue,
                            opacity: cursorOpacity(frame, frame >= 492 && frame < 524),
                          }}
                        />
                      </>
                    )}
                  </div>

                  {/* Keyboard Hints Line */}
                  <div style={{ marginTop: 10, paddingTop: 12, borderTop: `1px solid ${color.line}` }}>
                    <div>
                      Local: <span style={{ color: color.blue }}>http://localhost:3000</span>
                      {hintsVisible > 0.05 ? (
                        <Badge tone="amber" style={{ marginLeft: 10, padding: '1px 8px', fontSize: 15, opacity: hintsVisible }}>a</Badge>
                      ) : null}
                    </div>
                    <div style={{ marginTop: 6 }}>
                      <span
                        style={{
                          backgroundColor: alpha(color.amber, 22 * hintCopied),
                          borderRadius: 5,
                          padding: '1px 5px',
                        }}
                      >
                        src/session.ts:43:7
                      </span>
                      {hintsVisible > 0.05 ? (
                        <Badge tone="amber" style={{ marginLeft: 10, padding: '1px 8px', fontSize: 15, opacity: hintsVisible }}>s</Badge>
                      ) : null}
                      <span style={{ marginLeft: 14, color: color.muted }}>7c48a91</span>
                      {hintsVisible > 0.05 ? (
                        <Badge tone="amber" style={{ marginLeft: 8, padding: '1px 8px', fontSize: 15, opacity: hintsVisible }}>f</Badge>
                      ) : null}
                    </div>
                    {hintCopied > 0.05 && secretBlockIn < 0.5 ? (
                      <div style={{ marginTop: 10 }}>
                        <Done progress={hintCopied}>Copied src/session.ts:43:7 · ⌘⌥H opens</Done>
                      </div>
                    ) : null}
                  </div>

                  {/* Command Block + Live Redaction Sweep */}
                  {secretBlockIn > 0.02 ? (
                    <div
                      style={{
                        marginTop: 18,
                        padding: '14px 16px',
                        borderRadius: 11,
                        position: 'relative',
                        overflow: 'hidden',
                        backgroundColor: alpha(redacted ? color.green : color.blue, 7),
                        border: `1px solid ${alpha(redacted ? color.green : color.blue, 34)}`,
                        opacity: secretBlockIn,
                        transform: `translateY(${(1 - secretBlockIn) * 10}px)`,
                      }}
                    >
                      {/* Glowing redaction scan line */}
                      {redactSweep > 0.01 && redactSweep < 0.99 ? (
                        <div
                          style={{
                            position: 'absolute',
                            top: 0,
                            bottom: 0,
                            left: `${redactSweep * 100}%`,
                            width: 4,
                            backgroundColor: color.green,
                            boxShadow: `0 0 26px 8px ${alpha(color.green, 55)}`,
                          }}
                        />
                      ) : null}
                      <div style={{ display: 'flex', alignItems: 'center', gap: 10, marginBottom: 6, fontSize: 15 }}>
                        <Badge tone="violet" style={{ padding: '2px 9px', fontSize: 13 }}>
                          <BookmarkIcon size={13} /> Bookmarked block
                        </Badge>
                        {redacted ? (
                          <Done progress={revealAt(frame, fps, 770)} style={{ padding: '2px 9px', fontSize: 13 }}>
                            2 secrets redacted locally
                          </Done>
                        ) : null}
                      </div>
                      <div>
                        › curl -H &quot;Authorization:{' '}
                        {redacted ? (
                          <span style={{ color: color.red, backgroundColor: alpha(color.red, 14), padding: '1px 7px', borderRadius: 5 }}>
                            [REDACTED]
                          </span>
                        ) : (
                          'Bearer eyJhbGciOi…'
                        )}
                        &quot; https://api.dev/me
                      </div>
                      <div style={{ marginTop: 4, color: color.muted }}>
                        HTTP/2 200 · token=
                        {redacted ? (
                          <span style={{ color: color.red, backgroundColor: alpha(color.red, 14), padding: '1px 7px', borderRadius: 5 }}>
                            [REDACTED]
                          </span>
                        ) : (
                          'ghp_9xK2mP7qR4…'
                        )}
                      </div>
                    </div>
                  ) : null}
                </Terminal>

                {/* Zsh Completion Popover */}
                <Overlay progress={completionMenu} style={{ position: 'absolute', left: 26, top: 100, width: 340, zIndex: 4 }}>
                  <Panel title="zsh completions · Return accepts" style={{ boxShadow: `0 18px 44px ${alpha(color.shadow, 20)}` }}>
                    <ListRow active={frame >= 554}>feat/reconnect</ListRow>
                    <ListRow active={frame < 554}>main</ListRow>
                  </Panel>
                </Overlay>
              </div>

              {/* Split Right + Split Down Panes */}
              {splitRight > 0.01 ? (
                <div
                  style={{
                    flex: splitRight * 0.92,
                    minWidth: 0,
                    opacity: Math.min(1, splitRight * 1.4),
                    display: 'flex',
                    flexDirection: 'column',
                    gap: 12,
                    overflow: 'hidden',
                  }}
                >
                  <Panel title="tests · split right (⌘D)" style={{ flex: 1, minHeight: 0 }}>
                    <Terminal
                      frame={frame}
                      fontSize={19}
                      command="bun test"
                      after={<div style={{ color: color.green, marginTop: 10 }}>37 pass · 0 fail · 1.28 s</div>}
                    />
                  </Panel>
                  {splitDown > 0.01 ? (
                    <Panel title="devbox · SSH logs (⌘⇧D)" style={{ flex: splitDown, minHeight: 0, opacity: Math.min(1, splitDown * 1.4), overflow: 'hidden' }}>
                      <Code
                        lines={[
                          '[ssh] connected devbox via ~/.ssh/config',
                          '[watch] src/session.ts changed',
                          '[ready] http://localhost:3000',
                        ]}
                        frame={Math.max(0, frame - 344)}
                        style={{ fontSize: 17 }}
                      />
                    </Panel>
                  ) : null}
                </div>
              ) : null}

              {/* Command Palette Overlay */}
              <Overlay progress={palette} style={{ position: 'absolute', left: '24%', right: '24%', top: 56, zIndex: 5 }}>
                <Panel title="Command Palette · ⌘P" style={{ boxShadow: `0 24px 64px ${alpha(color.shadow, 24)}` }}>
                  <div className="font-mono" style={{ padding: '14px 20px', fontSize: 22, borderBottom: `1px solid ${color.line}` }}>
                    {paletteQuery || <span style={{ color: color.faint }}>Search commands…</span>}
                  </div>
                  <ListRow active trailing={<Badge style={{ fontSize: 14, padding: '3px 9px' }}>⌘D</Badge>}>Split Right</ListRow>
                  <ListRow trailing={<Badge active={false} style={{ fontSize: 14, padding: '3px 9px' }}>⌘⇧D</Badge>}>Split Down</ListRow>
                  <div style={{ padding: '10px 16px', textAlign: 'right', borderTop: `1px solid ${color.line}` }}>
                    <Action active press={splitPress}>Return · Split Right</Action>
                  </div>
                </Panel>
              </Overlay>
            </div>
          </Shell>
        </div>
      </AbsoluteFill>

      {/* Floating Kinetic HUD Callouts synced to key moments */}
      <HudBubble
        en="OpenSSH config discovery"
        zh="自动发现 ~/.ssh/config 主机"
        tone="green"
        progress={during(frame, 138, 224, 14)}
        style={{ left: 378, top: 344 }}
      />
      <HudBubble
        en="Templates & Quick Launch"
        zh="一键应用多面板工作区模板"
        tone="violet"
        stem="right"
        progress={during(frame, 396, 472, 14)}
        style={{ right: 118, top: 244 }}
      />
      <HudBubble
        en="Local redaction & Read-Only"
        zh="本地敏感信息脱敏 · 面板只读保护"
        tone="amber"
        stem="right"
        progress={during(frame, 766, 876, 14)}
        style={{ right: 112, top: 690 }}
      />
    </AbsoluteFill>
  );
};
