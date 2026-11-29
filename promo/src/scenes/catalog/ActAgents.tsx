import { AbsoluteFill } from 'remotion';
import { Chip, HudBubble, Keycap } from '../../components/Hud';
import { AgentIcon, BranchIcon, SearchIcon } from '../../components/Icons';
import { during, linear, mix, pop, ramp, SPRING } from '../../lib/motion';
import { typedLength } from '../../lib/typing';
import { alpha, color } from '../../theme';
import { Action, Badge, Code, Done, ListRow, Panel, Progress, Setting, Shell, pressAt, revealAt } from './Frame';

type ActProps = { frame: number; fps: number };

const RULE_LINES = [
  '[[agents]]',
  'id = "deploy-tool"',
  'name = "Deploy Tool"',
  'executables = ["deploy-tool"]',
  'screen_enabled = false',
];

// Act 3 (30–45s / 900 frames): AI Collaboration — 3-column orchestration stage
// (Human Approval, Prompt Queue, Context Draft) flowing into Native Conversation
// Forking and Explicit Program Reports.
export const ActAgents = ({ frame, fps }: ActProps) => {
  const titleIn = pop(frame, fps, 4, SPRING.snappy);
  const titleOut = ramp(frame, [72, 94], [1, 0]);
  const titleOpacity = Math.min(1, titleIn * 1.4) * titleOut;

  // Phase 1 (84–456f): 3-Column Kinetic Orchestration Stage
  const phase1Out = ramp(frame, [434, 466], [1, 0]);
  const phase2In = pop(frame, fps, 456, SPRING.camera);

  const card1 = pop(frame, fps, 86, SPRING.snappy);
  const card2 = pop(frame, fps, 102, SPRING.snappy);
  const card3 = pop(frame, fps, 118, SPRING.snappy);

  const allowPress = pressAt(frame, 186);
  const approved = revealAt(frame, fps, 192);
  const autoSend = revealAt(frame, fps, 250, true);
  const draftAdded = revealAt(frame, fps, 278);
  const draftNote = 'Keep the existing GET /projects schema.'.slice(
    0,
    typedLength('Keep the existing GET /projects schema.', frame, 290, 356),
  );
  const copyDraftPress = pressAt(frame, 376);
  const draftReady = revealAt(frame, fps, 384);

  // Phase 2 (456–900f): Native Conversation Fork + Live Program Reports & Rules
  const p2 = Math.max(0, frame - 456);
  const forkPress = pressAt(p2, 102);
  const forked = revealAt(p2, fps, 110, true);
  const reportProgress = ramp(p2, [58, 300], [0.24, 1]);
  const reportDone = p2 >= 292;

  return (
    <AbsoluteFill>
      {/* Kinetic Opener Beat */}
      {titleOpacity > 0.005 ? (
        <AbsoluteFill
          style={{
            alignItems: 'center',
            justifyContent: 'center',
            opacity: titleOpacity,
            transform: `translateY(${(1 - titleIn) * 26 - (1 - titleOut) * 20}px)`,
            pointerEvents: 'none',
            zIndex: 10,
          }}
        >
          <div style={{ textAlign: 'center', maxWidth: 1220 }}>
            <div className="font-sans" style={{ fontSize: 78, fontWeight: 750, letterSpacing: -2.2, lineHeight: 1.08, color: color.fg }}>
              Agents in parallel. <span style={{ color: color.amber }}>You stay in command.</span>
            </div>
            <div className="font-sans" style={{ marginTop: 18, fontSize: 32, color: color.muted, letterSpacing: 1.2 }}>
              审批把关、提示词队列、上下文草稿与原生会话分叉
            </div>
            <div style={{ marginTop: 34, display: 'flex', justifyContent: 'center', gap: 14 }}>
              {['Human Approval', 'Prompt Queue ⌘⇧M', 'Context Draft', 'Native Fork'].map((tag, index) => (
                <Chip key={tag} tone={index % 2 === 0 ? 'amber' : 'violet'} opacity={linear(frame, [16 + index * 6, 28 + index * 6])}>
                  {tag}
                </Chip>
              ))}
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Phase 1: 3-Column Interactive Swimlanes */}
      {phase1Out > 0.005 ? (
        <AbsoluteFill
          style={{
            padding: '126px 72px 86px',
            opacity: ramp(frame, [80, 102]) * phase1Out,
            transform: `scale(${mix(0.96, 1, phase1Out)}) translateY(${(1 - phase1Out) * -22}px)`,
          }}
        >
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1.08fr', gap: 24, height: '100%' }}>
            {/* Column 1: Agent Palette & Human Approval */}
            <div style={{ height: '100%', opacity: Math.min(1, card1 * 1.4), transform: `translateY(${(1 - card1) * 34}px)` }}>
              <Shell
                title="Agents · ⌘⌥A"
                toolbar={
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Keycap size={14} pressed={pressAt(frame, 132)}>⌘⌥A</Keycap>
                    <Badge tone={approved > 0.5 ? 'green' : 'red'} style={{ fontSize: 15, padding: '4px 10px' }}>
                      {approved > 0.5 ? 'Claude Code · Working' : 'Approval required'}
                    </Badge>
                  </div>
                }
              >
                <div style={{ padding: 20, display: 'flex', flexDirection: 'column', gap: 16, height: '100%', boxSizing: 'border-box' }}>
                  <Panel title="Human-controlled permission">
                    <div style={{ padding: 18 }}>
                      <div style={{ fontSize: 20, fontWeight: 650, color: color.fg }}>Allow edit to src/routes.ts?</div>
                      <div style={{ fontSize: 16, color: color.muted, marginTop: 6, lineHeight: 1.5 }}>
                        Zshell never auto-approves permissions or credentials.
                      </div>
                      <div style={{ marginTop: 18, display: 'flex', gap: 10, alignItems: 'center' }}>
                        {approved > 0.5 ? (
                          <Done progress={approved}>Approved by you</Done>
                        ) : (
                          <>
                            <Action active press={allowPress} style={{ fontSize: 16, padding: '7px 16px' }}>Allow</Action>
                            <Action style={{ fontSize: 16, padding: '7px 16px' }}>Deny</Action>
                          </>
                        )}
                      </div>
                    </div>
                  </Panel>

                  <Panel title="Live agents · ⌘⇧A Next Attention" style={{ flex: 1 }}>
                    <ListRow active trailing={<Badge tone={approved > 0.5 ? 'amber' : 'red'} style={{ fontSize: 13, padding: '2px 8px' }}>{approved > 0.5 ? 'Working' : 'Waiting'}</Badge>}>
                      <AgentIcon size={17} color={color.amber} /> Claude Code · atlas
                    </ListRow>
                    <ListRow trailing={<Badge tone="green" style={{ fontSize: 13, padding: '2px 8px' }}>Ready</Badge>}>
                      <AgentIcon size={17} color={color.green} /> Codex · api
                    </ListRow>
                    <ListRow trailing={<Badge tone="cyan" style={{ fontSize: 13, padding: '2px 8px' }}>Idle</Badge>}>
                      <AgentIcon size={17} color={color.cyan} /> Gemini CLI · docs
                    </ListRow>
                  </Panel>
                </div>
              </Shell>
            </div>

            {/* Column 2: Prompt Queue */}
            <div style={{ height: '100%', opacity: Math.min(1, card2 * 1.4), transform: `translateY(${(1 - card2) * 34}px)` }}>
              <Shell
                title="Prompt Queue · ⌘⇧M"
                toolbar={
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Keycap size={14} pressed={pressAt(frame, 232)}>⌘⇧M</Keycap>
                    <Badge tone="blue" style={{ fontSize: 15, padding: '4px 10px' }}>Original local zsh</Badge>
                  </div>
                }
              >
                <div style={{ padding: 20, display: 'flex', flexDirection: 'column', gap: 16, height: '100%', boxSizing: 'border-box' }}>
                  <Panel>
                    <Setting label="Auto-send at empty prompt" checked={autoSend} focus={autoSend > 0.1 && autoSend < 0.95} />
                  </Panel>
                  <Panel title="Queued tasks" style={{ flex: 1, display: 'flex', flexDirection: 'column' }}>
                    <ListRow
                      active={autoSend < 0.5}
                      trailing={
                        <Badge tone={autoSend > 0.5 ? 'green' : 'blue'} style={{ fontSize: 14, padding: '3px 10px' }}>
                          {autoSend > 0.5 ? 'Dispatched' : 'Next'}
                        </Badge>
                      }
                    >
                      <span className="font-mono" style={{ fontSize: 18 }}>pnpm test</span>
                    </ListRow>
                    <ListRow trailing={<Badge active={false} style={{ fontSize: 14, padding: '3px 9px' }}>#2</Badge>}>
                      <span className="font-mono" style={{ fontSize: 18 }}>git status</span>
                    </ListRow>
                    <ListRow trailing={<Badge active={false} style={{ fontSize: 14, padding: '3px 9px' }}>#3</Badge>}>
                      <span className="font-mono" style={{ fontSize: 18 }}>bun run build</span>
                    </ListRow>
                    <div style={{ marginTop: 'auto', padding: '12px 16px', borderTop: `1px solid ${color.line}`, fontSize: 16, color: color.muted, lineHeight: 1.5 }}>
                      Waits safely until zsh returns to an idle, empty prompt.
                    </div>
                  </Panel>
                </div>
              </Shell>
            </div>

            {/* Column 3: Agent Context Draft */}
            <div style={{ height: '100%', opacity: Math.min(1, card3 * 1.4), transform: `translateY(${(1 - card3) * 34}px)` }}>
              <Shell
                title="Agent Context Draft"
                toolbar={
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                    <Badge tone="violet" style={{ fontSize: 15, padding: '4px 10px' }}>Editable · per-project</Badge>
                    <span style={{ marginLeft: 'auto', fontSize: 15, color: color.muted }}>Never auto-submits</span>
                  </div>
                }
              >
                <div style={{ padding: 20, display: 'flex', flexDirection: 'column', gap: 14, height: '100%', boxSizing: 'border-box' }}>
                  <Panel title="Captured output & selection" style={{ flex: 1 }}>
                    <div className="font-mono" style={{ padding: 16, fontSize: 17, lineHeight: 1.65 }}>
                      <div style={{ color: color.muted }}># From bun test output</div>
                      <div style={{ color: color.red }}>FAIL src/routes.test.ts:42</div>
                      <div style={{ marginTop: 12, opacity: draftAdded, transform: `translateY(${(1 - draftAdded) * 8}px)` }}>
                        <div style={{ color: color.muted }}># Added note</div>
                        <div style={{ color: color.fg, marginTop: 4 }}>{draftNote}</div>
                      </div>
                    </div>
                  </Panel>
                  <div style={{ display: 'flex', alignItems: 'center', gap: 10, flexWrap: 'wrap' }}>
                    <Action active press={copyDraftPress} style={{ padding: '7px 14px', fontSize: 16 }}>Copy Draft</Action>
                    <Action active={frame >= 384} tone="violet" style={{ padding: '7px 14px', fontSize: 16 }}>Focus Agent</Action>
                    <Done progress={draftReady} style={{ marginLeft: 'auto', fontSize: 14 }}>Ready to paste</Done>
                  </div>
                </div>
              </Shell>
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      {/* Phase 2: Native Conversation Fork + Program Reports & agents.toml */}
      {phase2In > 0.005 ? (
        <AbsoluteFill
          style={{
            padding: '126px 72px 86px',
            opacity: Math.min(1, phase2In * 1.4),
            transform: `translateY(${(1 - phase2In) * 32}px)`,
          }}
        >
          <div style={{ display: 'grid', gridTemplateColumns: '1.16fr 0.84fr', gap: 26, height: '100%' }}>
            {/* Left: History + Physical Fork-in-New-Pane Split */}
            <Shell
              title="Agent Conversation History & Native Fork"
              toolbar={
                <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                  <Badge active>Recent</Badge>
                  <Badge active={false}>All</Badge>
                  <Badge active={false}>Archived</Badge>
                  <div style={{ marginLeft: 'auto', display: 'flex', alignItems: 'center', gap: 8, padding: '5px 12px', borderRadius: 8, border: `1px solid ${color.lineStrong}`, fontSize: 15, color: color.muted }}>
                    <SearchIcon size={15} /> Review API routes
                  </div>
                </div>
              }
            >
              <div style={{ display: 'flex', gap: 14, padding: 20, height: '100%', boxSizing: 'border-box' }}>
                {/* Original Thread */}
                <Panel title="Original · Claude Code" style={{ flex: 1, display: 'flex', flexDirection: 'column' }}>
                  <div style={{ padding: 18, display: 'flex', flexDirection: 'column', gap: 12, flex: 1 }}>
                    <div style={{ fontSize: 22, fontWeight: 650, color: color.fg }}>Review API routes</div>
                    <div className="font-mono" style={{ fontSize: 15, color: color.muted }}>~/src/atlas · ~/.claude</div>
                    <div style={{ fontSize: 17, lineHeight: 1.6, color: color.muted }}>
                      Keep GET /projects backward compatible while adding cursor pagination.
                    </div>
                    <div style={{ marginTop: 'auto', display: 'flex', gap: 10, flexWrap: 'wrap' }}>
                      <Action style={{ fontSize: 15, padding: '6px 12px' }}>Resume</Action>
                      <Action active press={forkPress} tone="violet" style={{ fontSize: 15, padding: '6px 12px' }}>
                        <BranchIcon size={15} /> Fork in New Pane
                      </Action>
                    </div>
                  </div>
                </Panel>

                {/* Forked Pane physically slides open beside original */}
                {forked > 0.01 ? (
                  <Panel
                    title="Forked Pane · independent branch"
                    style={{
                      flex: forked,
                      minWidth: 0,
                      opacity: Math.min(1, forked * 1.4),
                      borderColor: alpha(color.violet, 55),
                      boxShadow: `0 0 36px ${alpha(color.violet, 16)}`,
                      display: 'flex',
                      flexDirection: 'column',
                      overflow: 'hidden',
                    }}
                  >
                    <div style={{ padding: 18, display: 'flex', flexDirection: 'column', gap: 12, flex: 1 }}>
                      <Badge tone="violet" style={{ alignSelf: 'flex-start', fontSize: 14, padding: '3px 10px' }}>
                        <BranchIcon size={14} /> Provider-native fork
                      </Badge>
                      <div style={{ fontSize: 17, color: color.muted }}>
                        Inherited full context — source thread untouched.
                      </div>
                      <div className="font-mono" style={{ fontSize: 17, color: color.fg }}>
                        › Try an alternative error-handling strategy.
                      </div>
                      <div style={{ marginTop: 'auto' }}>
                        <Done progress={forked}>Local &amp; remote hosts supported</Done>
                      </div>
                    </div>
                  </Panel>
                ) : null}
              </div>
            </Shell>

            {/* Right: Live Program Report + agents.toml */}
            <div style={{ display: 'flex', flexDirection: 'column', gap: 20, height: '100%' }}>
              <Shell title="zshell +agent report --json" style={{ flex: 1 }}>
                <div style={{ padding: 18, display: 'flex', flexDirection: 'column', gap: 12 }}>
                  <ListRow
                    trailing={
                      <Badge tone={reportDone ? 'green' : 'amber'} style={{ fontSize: 15, padding: '4px 10px' }}>
                        {reportDone ? 'Ready' : 'Working'}
                      </Badge>
                    }
                  >
                    Deploy Tool · Explicit report
                  </ListRow>
                  <Progress value={reportProgress} label="Build & verify" tone={reportDone ? 'green' : 'cyan'} style={{ padding: '4px 14px' }} />
                  <div style={{ padding: '4px 14px', display: 'flex', gap: 10, flexWrap: 'wrap', alignItems: 'center' }}>
                    <Done>Tests</Done>
                    <Badge tone={reportDone ? 'green' : 'amber'}>Docs · {reportDone ? 'Done' : 'Running'}</Badge>
                    <span style={{ marginLeft: 'auto', fontSize: 14, color: color.muted }}>Native &gt; Program &gt; Screen</span>
                  </div>
                </div>
              </Shell>

              <Shell title="Custom Recognition · agents.toml (live reload)" style={{ flex: 1 }}>
                <div style={{ padding: 14 }}>
                  <Code lines={RULE_LINES} frame={Math.max(0, p2 - 20)} style={{ fontSize: 17, padding: '8px 14px', lineHeight: 1.55 }} />
                </div>
              </Shell>
            </div>
          </div>
        </AbsoluteFill>
      ) : null}

      <HudBubble
        en="Fork without mutating history"
        zh="原生会话分叉，并行探索不同思路"
        tone="violet"
        progress={during(frame, 586, 860, 14)}
        style={{ left: 108, bottom: 108 }}
      />
    </AbsoluteFill>
  );
};
