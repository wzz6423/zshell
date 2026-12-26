# Terminal

See the [terminal guide](../../web/content/docs/terminal.mdx) and [configuration reference](../../web/content/docs/configuration.mdx) for usage and defaults.

## Shells and session lifetime

| Capability | Behavior | Source |
| --- | --- | --- |
| Local PTY multiplexer and live-session preservation | The built-in multiplexer can keep local shells and jobs alive after normal Quit when preservation is enabled for those sessions. Quit and End All Sessions and a system restart end them. Restoring scrollback alone does not resume a process. | [2889bce](https://github.com/wzz6423/zshell/commit/2889bce07f78a954457699245d63c3d70b43fc6c), [abac727](https://github.com/wzz6423/zshell/commit/abac7273ed3598cf3e395b16a18006aae06a783c) |
| Background sleep | After five minutes parked, minimized or fully occluded, both backends pause rendering and skip periodic profile matching. Visible panes stay live. Persistent sessions with a verified controlling terminal poll the daemon every five seconds and read the foreground group on demand. Showing or focusing a pane restores its normal cadence without restarting jobs. | [Session](../../mac/zshell/TerminalSession.swift), [PTY monitor](../../mac/zshell/PersistentPTY.swift), [surface checks](../../mac/tests/test_terminal_background_sleep_surfaces.py), [terminal guide](../../web/content/docs/terminal.mdx#terminal-backends) |
| Global Quick Terminal | An independent workspace with splits. Reuse mode keeps the layout, focus and processes while hidden; fresh mode ends its temporary workspace when hidden. Reusable panes can use local session preservation. | [980c62b](https://github.com/wzz6423/zshell/commit/980c62bae3749b7e0d398f0346d62ee477110995) |
| New-session directory | Choose current shell, project root, home or a custom directory. Explicit directories, project pins and folder groups take precedence; splits keep the source pane's directory. | [cc29523](https://github.com/wzz6423/zshell/commit/cc295235737d75569baecd703d93ea463c1dcdb5) |
| Startup program and arguments | Configure an executable and arguments for newly opened local terminals instead of the account's login shell. Open sessions are unchanged. | [6bc3610](https://github.com/wzz6423/zshell/commit/6bc36109a9845e63bfea7acc44c5700c5a4ed7c3) |
| Terminal type (`TERM`) | Set a host-supported terminfo name for new local and SSH shells. Existing and preserved PTYs keep their initial value. | [17b20b1](https://github.com/wzz6423/zshell/commit/17b20b1b9dcea5546f8f2642da9e8585f8af1a1d) |
| Project and tab environment | New terminals inherit project variables and a login-shell initialization command. Tabs can override variables and inherit, replace or disable initialization. Existing processes are unchanged. | [26be009](https://github.com/wzz6423/zshell/commit/26be00994d866f9c412edac04e57c10cfc08102f) |

## Input and reuse

| Capability | Behavior | Source |
| --- | --- | --- |
| Saved quick commands | Insert at the prompt for editing or explicitly run. Parameterized presets accept text or dropdown values, preview the result and pass each value as a literal argument. They require an empty prompt in the original local zsh. | [ae98082](https://github.com/wzz6423/zshell/commit/ae98082423a2c398e4e19ae14adee74057418df7), [a00e8a4](https://github.com/wzz6423/zshell/commit/a00e8a4d77fe0548c029f6bce56e9697105c5c29) |
| Prompt queue | Each pane holds its own single-line entries. Sending is manual by default; opt-in automatic dispatch waits for completion and an empty original zsh prompt. Disabling the queue cancels pending sends without dropping drafts. | [bbf83a9](https://github.com/wzz6423/zshell/commit/bbf83a95f7df64bd3afb78e55e110d64a3af81ed), [cacb4c6](https://github.com/wzz6423/zshell/commit/cacb4c638798119867a6c7c506c367178e871a9b) |
| Shell completion | New local zsh and compatible shared remote zsh sessions offer command, argument and path suggestions. Existing plugins and key bindings take priority. | [fb477c1](https://github.com/wzz6423/zshell/commit/fb477c153de3d4642c635801fd1892d0ec1146b7) |
| Vim command hints | The Info panel can show searchable, mode-aware hints while Vim, Vi or Neovim is active. This change also made app language switching immediate. | [05b2132](https://github.com/wzz6423/zshell/commit/05b2132433714fccc654ebdfc4d0e34987a424ad) |
| Shift-Enter newline | A persisted input setting controls whether Shift-Enter sends a newline on either backend. | [15e65ea](https://github.com/wzz6423/zshell/commit/15e65eac4315a2cf442b121e783197389810bdc1) |
| Mouse and trackpad scrolling | Independent multipliers tune wheel and trackpad scrolling without changing the other device. | [73a6b8b](https://github.com/wzz6423/zshell/commit/73a6b8b022e034123130166edfb00989939c5a64) |
| Right-click action | Choose Context Menu, Paste or Copy or Paste. Modified clicks and a keyboard action still open the menu; paste keeps the usual confirmation rules. | [bf63cc0](https://github.com/wzz6423/zshell/commit/bf63cc014e7132eea6db7932a6faabb28a38d54f) |
| Copy on selection | Control whether dragging to select terminal text also copies it. Both backends follow the same preference. | [26026ed](https://github.com/wzz6423/zshell/commit/26026ed19f47520d46ee4c16089201df23d7066b) |
| Paste Selection | Paste text selected in the focused pane back into that pane without using the system clipboard or submitting it. Multiline text requires confirmation. | [d3c129f](https://github.com/wzz6423/zshell/commit/d3c129f75bb5079b9dde8236e6ede3b42fd944d3) |
| Read-only pane | Lock a pane against typing, paste, drops, queued sends and external input while keeping output, search, selection and copy. Unlocking never replays rejected input. | [9d7310f](https://github.com/wzz6423/zshell/commit/9d7310feceecf8719da7ce0957c8b86468ee978d) |
| Secure Keyboard Entry | The macOS input-protection toggle is active only while a terminal has focus and resets at app launch. It does not protect clipboard or terminal output. | [f610888](https://github.com/wzz6423/zshell/commit/f610888342d0f3c9a2240e0e5137e07da3c5d6a5) |

## Output, history and sharing

| Capability | Behavior | Source |
| --- | --- | --- |
| Command records and graphical history | Both backends expose shell-integrated command blocks. Search graphical history by command or directory, inspect timing and exit status, and jump to retained output or copy the command. | [ffaa322](https://github.com/wzz6423/zshell/commit/ffaa322006a87ecf27af0e7ff10a6158fd9ad7dd), [1d30009](https://github.com/wzz6423/zshell/commit/1d30009721156da94155f0e11ef5e38fe7daf082) |
| Command block actions | Use the block's context menu to copy its command, output or complete block, select its output, or put the command into a ready zsh prompt for editing without running it. | [523b425](https://github.com/wzz6423/zshell/commit/523b425e8b48a635049784fd3297cf3308c558f4) |
| Previous and Next Command Output | Step through retained blocks in the focused pane without changing shell input. This also works in read-only panes and Quick Terminal. | [485f418](https://github.com/wzz6423/zshell/commit/485f4181708ce537f96d429578a15f3ad8eb8391) |
| Copy Last Command Output | Copy the latest completed block as plain text without moving the viewport. If that block has no available output, leave the clipboard unchanged rather than copying an older block. | [86dbe01](https://github.com/wzz6423/zshell/commit/86dbe01044ab925ad4ecbf88b8728e75a4124973) |
| Command bookmarks | Mark and revisit blocks in one live session. Already discarded output cannot be recovered; closing the session or restarting clears its bookmarks. | [eb10bc0](https://github.com/wzz6423/zshell/commit/eb10bc07d0061d4bc48fb14c2fbe2cf60445c010) |
| Copy Mode | Browse and select retained text by keyboard in a read-only snapshot while the shell keeps running. Full-screen programs supply their current screen. | [a1351a9](https://github.com/wzz6423/zshell/commit/a1351a9bc63a112f6b9edd858b17e059649b2ef3) |
| Search Terminal Logs | Search retained terminal buffers across the current window's projects, tabs and panes, then jump to a match. | [49f4039](https://github.com/wzz6423/zshell/commit/49f403999805181549971735030668f488bc9731) |
| Visible text hints | Keyboard labels select paths, URLs, IP addresses and commit hashes on the visible screen. Copy keeps diagnostic line and column suffixes; opening uses the regular host actions. | [26212ef](https://github.com/wzz6423/zshell/commit/26212ef11d394f42ebf7a45e06aedde26cf88671) |
| Save Terminal Output | Export the focused pane's screen and retained scrollback as UTF-8 plain text. A save uses the snapshot captured when the dialog opened. | [4a4f3cb](https://github.com/wzz6423/zshell/commit/4a4f3cb81d8a31d20569df04957eafe714898091) |
| Redacted sharing preview | Review and edit a locally redacted selection, command output or terminal snapshot before copying or saving. Detection can miss secrets, so review the result before sharing. | [911b4c8](https://github.com/wzz6423/zshell/commit/911b4c87d8b05c945e1b167abb3e6ede176cf5ce) |

## Notifications

| Capability | Behavior | Source |
| --- | --- | --- |
| Terminal bell | Turn off bell sound, notification and Dock attention effects independently of the accessibility announcement. | [7efa21a](https://github.com/wzz6423/zshell/commit/7efa21a1b102c7d98f388f7a6e97db6fcb344fbc) |
| Command completion | Notify after a configurable runtime or on a nonzero exit. A separate one-shot reminder can watch the next command in the pane's original local zsh, even when automatic notices are off. | [a9e2b85](https://github.com/wzz6423/zshell/commit/a9e2b855c8c299e542cc6209853803435af1c839), [628ec08](https://github.com/wzz6423/zshell/commit/628ec0858f5a1906c887d1284d4768e9b1f8883f) |
| Output triggers | Match configured patterns against a completed command's retained output to notify on relevant results without polling the pane. | [2c9c638](https://github.com/wzz6423/zshell/commit/2c9c638dc1b6a25fe370fb4ad2052f00148d1d41) |
| Project mute | Persist a project's choice to silence routine delivery. History still records events and enabled agent attention notices can still surface. | [bb99d9e](https://github.com/wzz6423/zshell/commit/bb99d9ec754d948aeebae1d3fca209bee2b29dea) |
| Notification History and latest unread | Filter retained terminal and agent notices by unread, failed or pending, and return to their source pane. Jump to the newest unread notice with an available pane, or open unread history if none is available. | [095fedc](https://github.com/wzz6423/zshell/commit/095fedc7c304fd2a436098619d091c4df06733b9), [da1f4ee](https://github.com/wzz6423/zshell/commit/da1f4ee40716e60c56b0f6ba783ee20559ecd73b) |

## Rendering

| Capability | Behavior | Source |
| --- | --- | --- |
| Automatic terminal profiles | Apply the first matching enabled profile per pane, based on host, user, directory or foreground program. Manual selection remains available when matching is off. | [5caf6ed](https://github.com/wzz6423/zshell/commit/5caf6eddb48f2c4560d0e71cf6815d82a16c37de) |
| Theme scope and translucency | Apply a theme to terminals without changing the app chrome. Independently configure terminal background opacity and blur. | [0efaed1](https://github.com/wzz6423/zshell/commit/0efaed15f86ebfe29857726ba6e362c2c08380c6), [eda6b30](https://github.com/wzz6423/zshell/commit/eda6b3025e71cbc23ac4837b61c2f93277bdff7a) |
| Minimum text contrast | Adjust the text contrast target on both backends without restarting shells; the lowest setting leaves original ANSI colors unchanged. | [1661cf1](https://github.com/wzz6423/zshell/commit/1661cf1d7e958f505a6669c8722b6b08850cf6a5) |
| Padding color | Fill padding with the theme background or extend adjacent cell colors. The smart extension mode keeps prompt edges on the theme background. | [2650db1](https://github.com/wzz6423/zshell/commit/2650db1afd49b2a2c63d1079528e2abe2b728233) |
| Font shaping, fallback and cell spacing | Set font thickening strength, CJK fallback, row height and column width. OpenType features and ligatures control glyph shaping without changing editor or diff styles. | [7b3224a](https://github.com/wzz6423/zshell/commit/7b3224a750b46ee5cea1309a32ca44d6537e738a), [fc65219](https://github.com/wzz6423/zshell/commit/fc6521988325b345fbfb8eb6200abafed86fdf9b), [f99dc9f](https://github.com/wzz6423/zshell/commit/f99dc9f87ffd620b0ab353a7961f0b6cd29f0458) |
| Pane font size | Increase, decrease or reset only the focused pane. Reset uses its current profile or global size. Temporary adjustments are not restored after restart. | [6c1ce5a](https://github.com/wzz6423/zshell/commit/6c1ce5ae9e7ce1723fd859a22040a93d5dbc15e5) |
