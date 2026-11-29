import type { CSSProperties } from 'react';
import { AbsoluteFill, Img } from 'remotion';
import icon from '../../../../web/public/zshell-icon.png';
import { Chip, HudBubble } from '../../components/Hud';
import { BellIcon, BranchIcon, ShieldIcon } from '../../components/Icons';
import { during, linear, mix, pop, ramp, SPRING } from '../../lib/motion';
import { typedLength } from '../../lib/typing';
import { alpha, color } from '../../theme';
import { Action, Badge, Done, ListRow, Overlay, Panel, Setting, Shell, Terminal, pressAt, revealAt } from './Frame';

type ActProps = { frame: number; fps: number };

const DiffRow = ({ num, sign = ' ', text, highlight = false }: { num: number; sign?: string; text: string; highlight?: boolean }) => {
  const tone = sign === '+' ? color.green : sign === '-' ? color.red : color.fg;
  return (
    <div
      className="font-mono"
      style={{
        display: 'flex',
        gap: 12,
        padding: '6px 16px',
        fontSize: 18,
        lineHeight: 1.55,
        color: tone,
        backgroundColor: highlight ? alpha(color.blue, 10) : sign !== ' ' ? alpha(tone, 8) : 'transparent',
      }}
    >
      <span style={{ width: 24, color: color.faint, flexShrink: 0 }}>{num}</span>
      <span style={{ width: 12, flexShrink: 0 }}>{sign}</span>
      <span style={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{text}</span>
    </div>
  );
};

// Act 4 (45–60s / 900 frames): Diff, Ship & Craft — Live Editable Diff -> PR Approved,
// then Kinetic Trio (Persistence, Next-Command Alert, Auto-Profiles), culminating in a
// high-energy rhythmic Theme / Ligature / Quick-Command visual crescendo into BentoGrid.
export const ActShipCraft = ({ frame, fps }: ActProps) => {
  const titleIn = pop(frame, fps, 4, SPRING.snappy);
  const titleOut = ramp(frame, [66, 88], [1, 0]);
  const titleOpacity = Math.min(1, titleIn * 1.4) * titleOut;

  // Phase 1 (84–438f): Live Editable Split Diff + GitHub PR Approval
  const p1In = pop(frame, fps, 82, SPRING.camera);
  const p1Out = ramp(frame, [414, 444], [1, 0]);
  const split = revealAt(frame, fps, 128, true);
  const edited = frame >= 178;
  const saved = revealAt(frame, fps, 224);
  const prSlide = pop(frame, fps, 250, SPRING.camera);
  const approvePress = pressAt(frame, 344);
  const approved = revealAt(frame, fps, 352);

  // Phase 2 (438–676f): Kinetic Trio — Persistence · Next-Command Alert · Auto-Profile
  const p2Out = ramp(frame, [654, 682], [1, 0]);
  const t1 = pop(frame, fps, 438, SPRING.snappy);
  const t2 = pop(frame, fps, 452, SPRING.snappy);
  const t3 = pop(frame, fps, 466, SPRING.snappy);
  const oscProgress = ramp(frame, [468, 572]);
  const alertDone = revealAt(frame, fps, 576);
  const profileSwitched = revealAt(frame, fps, 540);
  const portKilled = revealAt(frame, fps, 558);

  // Phase 3 (676–900f): Rhythmic Theme Morph + Parameterized Quick Command Finale
  const p3In = pop(frame, fps, 676, SPRING.camera);
  const p3 = Math.max(0, frame - 676);
  const themeStage = p3 < 74 ? 0 : p3 < 148 ? 1 : 2; // Latte -> PaperColor -> Dark Mocha
  const cursors = ['bar', 'block', 'underline'] as const;
  const branchText = 'release/1.2'.slice(0, typedLength('release/1.2', p3, 24, 78));
  const quickRunPress = pressAt(p3, 134);
  const quickRan = revealAt(p3, fps, 142);

  const themePreviewStyles: CSSProperties[] = [
    { backgroundColor: '#eff1f5', color: '#4c4f69' },
    { backgroundColor: '#fffef8', color: '#333333' },
    { backgroundColor: '#1e1e2e', color: '#cdd6f4' },
  ];
  const themeNames = ['Catppuccin Latte', 'PaperColor Light', 'Catppuccin Mocha'] as const;

  return (
    <AbsoluteFill>
      {/* Kinetic Opener Beat */}
      {titleOpacity > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: titleOpacity,
            transform: `translateY(${(1 - titleIn) * 26 - (1 - titleOut) * 18}px)`,
            pointerEvents: 'none',
            zIndex: 10,
          }}
        >
          <div style={{ textAlign: 'center', maxWidth: 1220 }}>
            <div className="font-sans" style={{ fontSize: 78, fontWeight: 750, letterSpacing: -2.2, lineHeight: 1.08, color: color.fg }}>
              Diff, ship &amp; <span style={{ color: color.green }}>make it yours.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: color.muted, letterSpacing: 1.2 }}>
              可编辑 Diff、GitHub PR 审查、会话保活与实时主题定制
            </div>
            <div style={{ marginTop: 34, display: 'flex', justifyContent: 'center', gap: 14 }}>
              {['Editable Split Diff', 'GitHub PR Review', 'Session Persistence', 'Live Themes & Quick Cmds'].map((tag, index) => (
                <Chip key={tag} tone={index % 2 === 0 ? 'green' : 'blue'} opacity={linear(frame, [14 + index * 5, 24 + index * 5])}>
                  {tag}
                </Chip>
              ))}
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Phase 1: Live Editable Diff -> GitHub PR Review */}
      {p1Out > 0.005 ? (
        <AbsoluteFill
          style={{
            padding: '124px 76px 86px',
            opacity: ramp(frame, [80, 102]) * p1Out,
            transform: `translateY(${(1 - p1In) * 30 - (1 - p1Out) * 20}px)`,
          }}
        >
          <Shell
            title="atlas — Live Editable Diff & GitHub Pull Request #128"
            toolbar={
              <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                <BranchIcon size={19} color={color.blue} />
                <span className="font-mono" style={{ fontSize: 18, fontWeight: 600 }}>feat/reconnect</span>
                <Badge tone="green">#128 Open</Badge>
                <Badge active={false}>Safe Branch Delete · backup ref</Badge>
                <span style={{ marginLeft: 'auto', display: 'flex', gap: 8 }}>
                  <Action active={split >= 0.5} style={{ padding: '5px 12px', fontSize: 15 }}>Split</Action>
                  <Action active={edited} style={{ padding: '5px 12px', fontSize: 15 }}>Live Edit</Action>
                  <Action active={prSlide > 0.5} tone="green" style={{ padding: '5px 12px', fontSize: 15 }}>PR Review</Action>
                </span>
              </div>
            }
          >
            <div style={{ display: 'grid', gridTemplateColumns: `${mix(1.5, 1.06, prSlide)}fr ${mix(0.001, 0.94, prSlide)}fr`, height: '100%' }}>
              {/* Left: Unified -> Split Editable Diff */}
              <div style={{ borderRight: prSlide > 0.05 ? `1px solid ${color.line}` : 'none', display: 'flex', flexDirection: 'column', minWidth: 0 }}>
                <div style={{ display: 'flex', flex: 1, minHeight: 0, overflow: 'hidden' }}>
                  {split > 0.01 ? (
                    <div style={{ flex: split, minWidth: 0, opacity: Math.min(1, split * 1.4), borderRight: `1px solid ${color.line}`, overflow: 'hidden' }}>
                      <div style={{ padding: '12px 16px', fontSize: 16, color: color.muted, borderBottom: `1px solid ${color.line}` }}>Before · HEAD</div>
                      <DiffRow num={42} text="function reconnect() {" />
                      <DiffRow num={43} sign="-" text="  resetScrollback();" />
                      <DiffRow num={44} text="  attachTerminal();" />
                      <DiffRow num={45} text="}" />
                    </div>
                  ) : null}
                  <div style={{ flex: 1, minWidth: 0, overflow: 'hidden' }}>
                    <div style={{ padding: '12px 16px', fontSize: 16, color: edited ? color.blue : color.muted, borderBottom: `1px solid ${color.line}` }}>
                      {edited ? 'Working tree · editing live' : 'After · src/session.ts'}
                    </div>
                    <DiffRow num={42} text="function reconnect() {" />
                    {split < 0.5 ? <DiffRow num={43} sign="-" text="  resetScrollback();" /> : null}
                    <DiffRow
                      num={43}
                      sign="+"
                      highlight={edited}
                      text={edited ? '  restoreScrollback({ keepHistory: true, restoreCursor: true });' : '  restoreScrollback();'}
                    />
                    <DiffRow num={44} text="  attachTerminal();" />
                    <DiffRow num={45} text="}" />
                  </div>
                </div>
                <div style={{ padding: '14px 18px', borderTop: `1px solid ${color.line}`, display: 'flex', alignItems: 'center', gap: 12 }}>
                  <Action active={edited && saved < 0.5} press={pressAt(frame, 218)} style={{ padding: '6px 14px', fontSize: 15 }}>Save ⌘S</Action>
                  <Done progress={saved}>Saved straight to working tree</Done>
                </div>
              </div>

              {/* Right: Inline GitHub PR Review slides open */}
              {prSlide > 0.02 ? (
                <div style={{ padding: 22, display: 'flex', flexDirection: 'column', gap: 14, opacity: Math.min(1, prSlide * 1.4), overflow: 'hidden' }}>
                  <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
                    <span style={{ fontSize: 22, fontWeight: 650 }}>GitHub PR #128 · Review</span>
                    <Badge tone={approved > 0.5 ? 'green' : 'blue'}>{approved > 0.5 ? 'Approved' : 'Open thread'}</Badge>
                  </div>
                  <Panel style={{ padding: 16 }}>
                    <div style={{ fontSize: 15, color: color.muted }}>Reviewer · src/session.ts:43</div>
                    <div style={{ fontSize: 18, marginTop: 6 }}>Keep existing scrollback across reconnects?</div>
                    <div style={{ marginTop: 10, paddingTop: 10, borderTop: `1px solid ${color.line}`, color: color.green, fontSize: 17 }}>
                      You: Preserved scrollback + cursor state and verified with tests.
                    </div>
                  </Panel>
                  <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
                    <Action style={{ fontSize: 15, padding: '7px 13px' }}>Comment</Action>
                    <Action active tone="green" press={approvePress} style={{ fontSize: 15, padding: '7px 14px' }}>Approve</Action>
                    <Action style={{ fontSize: 15, padding: '7px 13px' }}>Request Changes</Action>
                  </div>
                  <div style={{ marginTop: 'auto' }}>
                    <Done progress={approved}>Review submitted · Ready to merge</Done>
                  </div>
                </div>
              ) : null}
            </div>
          </Shell>
        </AbsoluteFill>
      ) : null}

      {/* Phase 2: Kinetic Trio — Persistence, Next-Command Alert, Auto-Profiles */}
      {frame >= 432 && p2Out > 0.005 ? (
        <AbsoluteFill
          style={{
            padding: '126px 72px 86px',
            opacity: Math.min(1, t1 * 1.4) * p2Out,
            transform: `scale(${mix(0.96, 1, p2Out)})`,
          }}
        >
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr', gap: 24, height: '100%' }}>
            {/* Card 1: Session Persistence + Port Kill */}
            <div style={{ height: '100%', opacity: Math.min(1, t1 * 1.4), transform: `translateY(${(1 - t1) * 34}px)` }}>
              <Shell title="Session Persistence & Info · ⌘⇧I">
                <div style={{ padding: 20, display: 'flex', flexDirection: 'column', gap: 14, height: '100%', boxSizing: 'border-box' }}>
                  <Panel>
                    <Setting label="Keep sessions after quit" checked={1} />
                    <div style={{ padding: '10px 16px' }}>
                      <Done>Reconnected · live pid 3421</Done>
                    </div>
                  </Panel>
                  <Panel title="Listening ports & processes" style={{ flex: 1 }}>
                    <ListRow style={{ fontSize: 17 }} trailing={<span style={{ color: color.muted, fontSize: 15 }}>12 MiB</span>}>
                      <span className="font-mono">zsh 3418</span>
                    </ListRow>
                    <ListRow
                      active={portKilled < 0.5}
                      style={{ fontSize: 17 }}
                      trailing={
                        portKilled > 0.5 ? (
                          <Done progress={portKilled} style={{ fontSize: 13, padding: '3px 9px' }}>Killed</Done>
                        ) : (
                          <Action active press={pressAt(frame, 552)} tone="red" style={{ fontSize: 13, padding: '4px 10px' }}>Kill :3000</Action>
                        )
                      }
                    >
                      <span className="font-mono">node 3421</span>
                    </ListRow>
                  </Panel>
                </div>
              </Shell>
            </div>

            {/* Card 2: Next-Command Alert + OSC 9;4 */}
            <div style={{ height: '100%', opacity: Math.min(1, t2 * 1.4), transform: `translateY(${(1 - t2) * 34}px)` }}>
              <Shell
                title="Next-Command Alert"
                titleTrailing={
                  <Badge tone={alertDone > 0.5 ? 'green' : 'blue'} style={{ fontSize: 13, padding: '2px 9px' }}>
                    <BellIcon size={13} /> {alertDone > 0.5 ? 'Notified' : 'Armed'}
                  </Badge>
                }
              >
                <div style={{ height: '100%', display: 'flex', flexDirection: 'column', position: 'relative' }}>
                  <div style={{ height: 5, backgroundColor: alpha(color.fg, 8) }}>
                    <div style={{ height: '100%', width: `${oscProgress * 100}%`, backgroundColor: alertDone > 0.5 ? color.green : color.blue }} />
                  </div>
                  <div style={{ flex: 1 }}>
                    <Terminal frame={frame} fontSize={19} command="">
                      <div>› bun run build</div>
                      <div style={{ marginTop: 10, color: alertDone > 0.5 ? color.green : color.muted }}>
                        {alertDone > 0.5 ? 'Build complete · 32s · Exit 0' : `Compiling… ${Math.round(oscProgress * 100)}% (OSC 9;4)`}
                      </div>
                    </Terminal>
                  </div>
                  <Overlay progress={alertDone} style={{ position: 'absolute', left: 16, right: 16, bottom: 18 }}>
                    <Panel title="macOS Notification" style={{ boxShadow: `0 18px 40px ${alpha(color.shadow, 20)}` }}>
                      <div style={{ padding: '12px 16px', fontSize: 17 }}>
                        <div style={{ fontWeight: 650 }}>Zshell — Command finished</div>
                        <div style={{ color: color.muted, marginTop: 3 }}>bun finished · 32s · click to jump</div>
                      </div>
                    </Panel>
                  </Overlay>
                </div>
              </Shell>
            </div>

            {/* Card 3: Automatic Terminal Profiles */}
            <div style={{ height: '100%', opacity: Math.min(1, t3 * 1.4), transform: `translateY(${(1 - t3) * 34}px)` }}>
              <Shell title="Auto Terminal Profiles">
                <div style={{ padding: 20, display: 'flex', flexDirection: 'column', gap: 14, height: '100%', boxSizing: 'border-box' }}>
                  <Panel>
                    <Setting label="Match" value="*/src/atlas* · zsh" focus={profileSwitched > 0.3} />
                    <Setting label="Env" value="PROJECT_MODE=review" />
                  </Panel>
                  <Panel
                    title={profileSwitched > 0.5 ? 'Review theme · Block cursor' : 'Default · Bar cursor'}
                    style={{
                      flex: 1,
                      borderColor: profileSwitched > 0.5 ? alpha(color.violet, 50) : color.line,
                    }}
                  >
                    <Terminal
                      frame={frame}
                      fontSize={19}
                      shape={profileSwitched > 0.5 ? 'block' : 'bar'}
                      command="echo $PROJECT_MODE"
                      style={profileSwitched > 0.5 ? { backgroundColor: '#eff1f5' } : undefined}
                      after={
                        <div style={{ marginTop: 10 }}>
                          <Done progress={profileSwitched}>Switched live · pid kept</Done>
                        </div>
                      }
                    />
                  </Panel>
                </div>
              </Shell>
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Phase 3: Rhythmic Visual Finale — Live Themes, Ligatures & Quick Commands */}
      {p3In > 0.005 ? (
        <AbsoluteFill
          style={{
            padding: '124px 76px 86px',
            opacity: Math.min(1, p3In * 1.4),
            transform: `translateY(${(1 - p3In) * 30}px)`,
          }}
        >
          <div style={{ display: 'grid', gridTemplateColumns: '1.12fr 0.88fr', gap: 26, height: '100%' }}>
            {/* Left: Live Theme + Ligatures + CJK + Cursor Morph */}
            <Shell
              title={`Appearance — ${themeNames[themeStage]}`}
              toolbar={
                <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                  {themeNames.map((name, index) => (
                    <Badge key={name} active={index === themeStage} tone={index === 2 ? 'violet' : 'blue'} style={{ fontSize: 14, padding: '4px 10px' }}>
                      {name}
                    </Badge>
                  ))}
                  <Badge active={false} style={{ marginLeft: 'auto', fontSize: 14, padding: '4px 10px' }}>
                    {['Bar', 'Block', 'Underline'][themeStage]} cursor
                  </Badge>
                </div>
              }
            >
              <div
                style={{
                  height: '100%',
                  padding: 22,
                  boxSizing: 'border-box',
                  background: `repeating-linear-gradient(135deg, ${alpha(color.blue, 12)} 0 38px, ${alpha(color.violet, 8)} 38px 76px)`,
                }}
              >
                <Panel style={{ height: '100%', borderColor: themeStage === 2 ? '#45475a' : color.lineStrong }}>
                  <Terminal
                    frame={frame}
                    fontSize={24}
                    shape={cursors[themeStage]}
                    command="git diff --stat"
                    style={{
                      ...themePreviewStyles[themeStage],
                      fontVariantLigatures: 'normal',
                      fontFeatureSettings: '"liga" 1, "calt" 1, "zero" 1',
                    }}
                  >
                    <div style={{ display: 'flex', gap: 8, marginBottom: 20 }}>
                      {['#df4c4c', '#169652', '#d18a20', '#346bce', '#8750b0', '#087c99'].map((swatch) => (
                        <span key={swatch} style={{ height: 24, flex: 1, borderRadius: 6, backgroundColor: swatch }} />
                      ))}
                    </div>
                    <div>const ready = value !== null;</div>
                    <div>const ship = () =&gt; ready;</div>
                    <div style={{ marginTop: 18 }}>终端在中心。项目在掌握。</div>
                    <div style={{ opacity: 0.65 }}>JetBrains Mono + PingFang SC · 日本語 · 한국어</div>
                  </Terminal>
                </Panel>
              </div>
            </Shell>

            {/* Right: Parameterized Quick Commands + Permissions Helper + Ecosystem */}
            <div style={{ display: 'flex', flexDirection: 'column', gap: 20, height: '100%' }}>
              <Shell title="Parameterized Quick Commands" style={{ flex: 1.15 }}>
                <div style={{ padding: 18, display: 'flex', flexDirection: 'column', gap: 12 }}>
                  <div className="font-mono" style={{ padding: '10px 14px', borderRadius: 10, backgroundColor: alpha(color.blue, 7), color: color.blue, fontSize: 17 }}>
                    ./deploy --environment {'{{env}}'} --branch {'{{branch}}'}
                  </div>
                  <Panel>
                    <Setting label="env (Dropdown)" value={<Badge tone="violet" style={{ fontSize: 14, padding: '2px 9px' }}>production ▾</Badge>} />
                    <Setting label="branch (Text)" value={<span className="font-mono">{branchText || 'main'}</span>} />
                  </Panel>
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Action active press={quickRunPress} style={{ padding: '6px 14px', fontSize: 15 }}>Run Command</Action>
                    <Done progress={quickRan}>Inserted safely into zsh</Done>
                  </div>
                </div>
              </Shell>

              <Shell title="Permissions Helper · 17 Languages · Tools" style={{ flex: 0.85 }}>
                <div style={{ padding: 18, display: 'flex', alignItems: 'center', gap: 16 }}>
                  <Img src={icon} style={{ width: 56, height: 56, flexShrink: 0 }} />
                  <div style={{ fontSize: 16, lineHeight: 1.55, color: color.muted }}>
                    <div style={{ fontWeight: 650, color: color.fg, display: 'flex', alignItems: 'center', gap: 8 }}>
                      <ShieldIcon size={17} color={color.green} /> Draggable macOS Permission Helper
                    </div>
                    <div>Homebrew · GitHub CLI · Quiet.md · Controlled Updates</div>
                  </div>
                </div>
              </Shell>
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      <HudBubble
        en="Edit directly inside the diff"
        zh="Diff 内直接修改保存，无缝衔接 PR 审查"
        tone="green"
        progress={during(frame, 174, 290, 14)}
        style={{ left: 108, bottom: 112 }}
      />
    </AbsoluteFill>
  );
};
