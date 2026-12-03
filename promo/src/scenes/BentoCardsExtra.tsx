import { Keycap } from '../components/Hud';
import { CheckIcon } from '../components/Icons';
import { AnimatedBeam } from '../components/MotionPrimitives';
import { during, linear, mix, pop, SPRING } from '../lib/motion';
import { alpha, color } from '../theme';
import type { CardProps } from './BentoCards';

const Keys = ({ keys, pressed = 0 }: { keys: string[]; pressed?: number }) => (
  <span style={{ display: 'inline-flex', gap: 5 }}>
    {keys.map((key) => (
      <Keycap key={key} size={13} pressed={pressed}>{key}</Keycap>
    ))}
  </span>
);

const WORKTREES = [
  { branch: 'feat/task', at: 150, tone: color.amber, setup: true },
  { branch: 'fix/parser', at: 240, tone: color.violet, setup: false },
];

const BRANCH_TOP = 52;
const BRANCH_GAP = 50;
// Half the height of a branch label, so the trunk meets each connector.
const BRANCH_MID = 18;

export const WorktreeCard = ({ frame, fps }: CardProps) => {
  const branches = WORKTREES.map((worktree) => ({ ...worktree, grow: pop(frame, fps, worktree.at, SPRING.snappy) }));
  // The trunk stops at the newest branch instead of running into the shortcut row.
  const trunk = branches.reduce((reach, branch, index) => mix(reach, BRANCH_TOP + BRANCH_MID + index * BRANCH_GAP, branch.grow), 41);
  return (
    <>
      <div style={{ position: 'relative', height: 150 }}>
        <div style={{ position: 'absolute', left: 9, top: 10, height: trunk - 10, width: 2, backgroundColor: alpha(color.blue, 50) }} />
        <div className="font-mono" style={{ position: 'absolute', left: 0, top: 0, display: 'flex', alignItems: 'center', gap: 12, fontSize: 18, color: color.fg }}>
          <span style={{ width: 20, height: 20, borderRadius: 999, backgroundColor: '#ffffff', border: `2px solid ${color.blue}` }} />
          main
        </div>
        {branches.map((branch, index) => (
          <div key={branch.branch} style={{ position: 'absolute', left: 10, top: BRANCH_TOP + index * BRANCH_GAP, display: 'flex', alignItems: 'center', gap: 8 }}>
            <span style={{ width: 28 * branch.grow, height: 2, backgroundColor: branch.tone }} />
            <span
              className="font-mono"
              style={{
                padding: '6px 12px',
                borderRadius: 9,
                fontSize: 16.5,
                fontWeight: 600,
                color: branch.tone,
                backgroundColor: alpha(branch.tone, 11),
                border: `1px solid ${alpha(branch.tone, 42)}`,
                opacity: Math.min(1, branch.grow * 1.5),
                transform: `translateX(${(1 - branch.grow) * -10}px)`,
              }}
            >
              {branch.branch}
            </span>
            {branch.setup ? (
              <span
                className="font-mono"
                style={{
                  display: 'inline-flex',
                  alignItems: 'center',
                  gap: 4,
                  padding: '4px 8px',
                  borderRadius: 7,
                  fontSize: 12,
                  fontWeight: 600,
                  color: color.green,
                  backgroundColor: alpha(color.green, 11),
                  opacity: linear(frame, [182, 198]),
                }}
              >
                <CheckIcon size={12} color={color.green} strokeWidth={2.5} />
                setup
              </span>
            ) : null}
          </div>
        ))}
      </div>
      <div className="font-sans" style={{ display: 'flex', alignItems: 'center', gap: 12, fontSize: 16, color: color.muted }}>
        <Keys keys={['Cmd', 'Opt', 'T']} pressed={Math.max(...WORKTREES.map((worktree) => during(frame, worktree.at - 8, worktree.at + 12, 5)))} />
        New Session in Worktree
      </div>
    </>
  );
};

const DROP_AT = 190;
const REATTACH_AT = 330;
const REMOTE_JOB = ['Compiling 41 / 96', 'Compiling 58 / 96', 'Compiling 77 / 96', 'Compiling 96 / 96'];

export const RemoteCard = ({ frame, fps }: CardProps) => {
  const link = Math.max(0, Math.min(1, 1 - pop(frame, fps, DROP_AT, SPRING.snappy) + pop(frame, fps, REATTACH_AT, SPRING.snappy)));
  const attached = link > 0.5;
  const tone = attached ? color.green : color.amber;
  const beamPhase = ((frame * 0.015) % 1 + 1) % 1;
  // The job keeps advancing through the gap: that is the whole point.
  const step = Math.min(REMOTE_JOB.length - 1, Math.floor(linear(frame, [120, 400]) * REMOTE_JOB.length));
  return (
    <>
      <div style={{ display: 'flex', alignItems: 'center' }}>
        <div className="font-sans" style={{ padding: '12px 16px', borderRadius: 12, fontSize: 19, fontWeight: 650, color: color.fg, backgroundColor: alpha(color.fg, 4), border: `1px solid ${color.lineStrong}`, opacity: mix(0.45, 1, link) }}>
          Zshell
        </div>
        <div style={{ flex: 1, height: 24, margin: '0 8px', display: 'flex', alignItems: 'center' }}>
          <svg width="100%" height="24" viewBox="0 0 200 24" preserveAspectRatio="none">
            <line
              x1="0"
              y1="12"
              x2="200"
              y2="12"
              stroke={attached ? alpha(color.green, 35) : alpha(color.amber, 40)}
              strokeWidth="2.5"
              strokeDasharray={attached ? undefined : '6 6'}
            />
            {attached ? (
              <AnimatedBeam
                id="remote-link"
                d="M 0 12 L 200 12"
                progress={beamPhase}
                baseColor={alpha(color.green, 28)}
                pulseColor="#059669"
                strokeWidth={3}
                pulseLength={240}
              />
            ) : null}
          </svg>
        </div>
        <div className="font-mono" style={{ padding: '12px 16px', borderRadius: 12, fontSize: 17, fontWeight: 600, color: color.cyan, backgroundColor: alpha(color.cyan, 9), border: `1px solid ${alpha(color.cyan, 42)}` }}>
          zshell-server
        </div>
      </div>
      <div className="font-mono" style={{ marginTop: 14, fontSize: 15.5, color: color.faint }}>tailscale://devbox:7373</div>
      <div
        className="font-mono"
        style={{ marginTop: 14, padding: '12px 16px', borderRadius: 12, fontSize: 17, backgroundColor: alpha(color.raised, 70), border: `1px solid ${color.line}`, color: color.muted }}
      >
        {REMOTE_JOB[step]}
        <div style={{ marginTop: 10, height: 5, borderRadius: 999, backgroundColor: alpha(color.fg, 7), overflow: 'hidden' }}>
          <div style={{ width: `${linear(frame, [120, 400], [30, 100])}%`, height: '100%', borderRadius: 999, backgroundColor: color.blue }} />
        </div>
      </div>
      <div className="font-sans" style={{ marginTop: 14, display: 'flex', alignItems: 'center', gap: 9, fontSize: 16.5, fontWeight: 550, color: tone }}>
        <span style={{ width: 8, height: 8, borderRadius: 999, backgroundColor: tone }} />
        {attached ? (frame >= REATTACH_AT ? 'Reattached · screen and scrollback restored' : 'Attached') : 'Client closed · remote work continues'}
      </div>
    </>
  );
};
