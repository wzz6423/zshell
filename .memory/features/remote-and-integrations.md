# Remote access, agents and automation

See [shared remote sessions](../../web/content/docs/remote-sessions.mdx), [automation](../../web/content/docs/automation.mdx), [browser panes](../../web/content/docs/browser.mdx) and [processes and ports](../../web/content/docs/session-info.mdx) for usage details.

## SSH and shared sessions

| Capability | Behavior | Source |
| --- | --- | --- |
| Remote SSH projects | Open project terminals on an SSH host and read Git and file-tree state on that host. Direct SSH shells require normal host authentication; Zshell does not rewrite SSH configuration. | [2cf6eff](https://github.com/wzz6423/zshell/commit/2cf6eff937309191feaca81def9f7aeb1105e33f) |
| Saved SSH credentials | Save password or private-key authentication with the connection. Secret material is stored in macOS Keychain. | [96f00f0](https://github.com/wzz6423/zshell/commit/96f00f06f5bc8368bbeb4424f4834176209ab7d0) |
| OpenSSH host discovery | Select named hosts from the user's OpenSSH configuration without connecting or executing `Match exec`. Discovered values populate connection fields; discovery does not modify the configuration. | [86cc08e](https://github.com/wzz6423/zshell/commit/86cc08edb0abb3d8d0a56878712f9cd96fe4c70d) |
| Shared sessions over SSH or Tailscale | An optional host daemon owns remote PTYs. Connected clients share output; input control is explicit. Detaching or losing a client connection leaves host processes running. | [54d1b06](https://github.com/wzz6423/zshell/commit/54d1b061cd07522d2930d7301e64c42eda4ae1fa), [89cb564](https://github.com/wzz6423/zshell/commit/89cb564fb6490c2aea8a8c91d972bf226737a025) |
| Remote status, files and paste | Inspect remote session processes; upload explicitly selected or pasted files and clipboard images. Remote paste supplies shell-quoted paths without running a command. | [3f8ef32](https://github.com/wzz6423/zshell/commit/3f8ef32b73422dabc19a4db689cb7c3f2566828d), [f4d1ad4](https://github.com/wzz6423/zshell/commit/f4d1ad49842e52e1b44a7bcc8527cec849a022d9) |
| Process sorting | Info keeps the selected order across local and shared host sample refreshes. CPU and resident memory use raw values, names use natural order, and PID breaks ties. Default restores sample order. Remote rows stay read-only. | [Panel](../../mac/zshell/SessionInfoPanel.swift), [surface tests](../../mac/tests/SessionProcessSurfaceTests.swift), [guide](../../web/content/docs/session-info.mdx#processes) |
| Remote localhost previews | In SSH and shared remote projects, browser panes reach the host's localhost services through SSH forwarding. Panes in one remote project share site data and keep it separate from other projects. | [14544fd](https://github.com/wzz6423/zshell/commit/14544fd2737c8831dd47a9ef4966991daf4d584c) |

## Browser panes

| Capability | Behavior | Source |
| --- | --- | --- |
| Import browser data | Preview selected Chrome or Firefox data categories before importing them. Imported tabs and history are bounded; project choice determines the destination browser storage. | [e30cd15](https://github.com/wzz6423/zshell/commit/e30cd150f3713f004406950135375104c1da9029) |
| Page inspection and saved state | Capture an unselected page, return bounded JSON results from page scripts, and save or load supported login state. Navigation and project restrictions still apply; state files contain credentials and must remain private. | [e6a89d4](https://github.com/wzz6423/zshell/commit/e6a89d475eaed70e7ee3d0b11d1c774b95e44fcc) |
| Ad and tracker filtering | Apply configurable ABP lists to WebKit requests. List rules are bounded; unsupported filters are skipped conservatively and compatibility is not equivalent to a full filtering extension. | [0f767f5](https://github.com/wzz6423/zshell/commit/0f767f55102d5c8da640f982e7170fe7c517f16a) |
| Local WebExtensions | Install compatible extension directories or ZIPs into Zshell and review requested permissions. Support is limited to WebKit's available extension APIs; installation does not fetch an extension from a store. | [f773127](https://github.com/wzz6423/zshell/commit/f7731270426380ef01b7a5f1439c53ffa4fbd47f) |
| Browser access to local terminal panes | Pair an explicitly approved browser with panes opened on the Mac. Access is off by default; pairing authorizes a named client for a particular address. This does not expose remote hosts or create new shells. | [a1ab0d9](https://github.com/wzz6423/zshell/commit/a1ab0d986d5c7dfdac437ea1478fa8738871c54b) |
| Find text on the current page | Search page text without changing page contents; matches wrap through the document. | [ebc52e0](https://github.com/wzz6423/zshell/commit/ebc52e0f7eff5c858b113bfc523ad0d5bfb180bb) |

## Agent integrations and inspection

| Capability | Behavior | Source |
| --- | --- | --- |
| Agent usage | Show available usage and limits reported by supported integrations. Unavailable provider data is not fabricated. | [754e7e6](https://github.com/wzz6423/zshell/commit/754e7e655e96bee13911f1832fc26c3de4dc227b) |
| Progress and attention states | Display progress and attention using provider lifecycle events or explicit reports. Screen-derived evidence is secondary; it does not prove completion or approve a request. | [77a126c](https://github.com/wzz6423/zshell/commit/77a126ca1a641415a102a1b164a744de5c6f76a7) |
| Verified conversation restoration and history | Bind a pane to its verified provider conversation instead of choosing one by directory. Search saved history and resume that exact conversation with its original directory and configuration. Deleting Zshell's history record does not delete provider files. | [f477ea9](https://github.com/wzz6423/zshell/commit/f477ea9cc98da0d1e206bf50729b75ac6b110759), [de6f082](https://github.com/wzz6423/zshell/commit/de6f082b3f2dc24886c8fc86968123bfb27e8145) |
| Native-context conversation fork | Fork supported provider conversations into an independent pane while leaving the source session intact. Confirmation depends on the new pane reporting a verified independent session. | [88fc3e2](https://github.com/wzz6423/zshell/commit/88fc3e2911cef555d211db45ef95e83248d9a9d0) |
| Running-agent palette | Search agent-active sessions across projects and focus one. Ordering prioritizes blocked and completed work before active and idle sessions. | [609a9ba](https://github.com/wzz6423/zshell/commit/609a9ba4974ea0f9873e5df2f39190fe1d574f83) |
| Agent Sessions in the command palette | Search pending sessions directly or open the [agent palette](../../mac/zshell/AgentPalette.swift) for all agents in this window. [Command results](../../mac/zshell/CommandPaletteView.swift) and the agent list track selection by session ID as statuses change. [Jumping](../../mac/zshell/TerminalManager.swift) resolves the current pane and acknowledges a completion; browsing does not. Automation stays project-scoped. | [#458](https://github.com/wzz6423/zshell/pull/458) · [Surface tests](../../mac/tests/test_agent_palette_surfaces.py) · [Guide](../../web/content/docs/automation.mdx) |
| Agent recognition controls | Configure local recognition rules and independent switches for command recognition and screen-state inference. Provider lifecycle and explicit reports retain priority; screen evidence is limited to live terminal content. | [dfb45f8](https://github.com/wzz6423/zshell/commit/dfb45f872a6da59efb7fc41730b17752cd733fe7) |
| Keep Mac awake during local agent work | Optionally prevent automatic idle sleep while local agent work is active. Remote agents do not count; manual sleep and lid close remain under macOS control. | [0d68483](https://github.com/wzz6423/zshell/commit/0d68483861715895453cb38c712070b6eb670a68) |
| Browser-pane automation | Let a project agent inspect, fill or capture that project's open page. Explicitly scoped URL, page and interaction restrictions continue to apply. | [59c133b](https://github.com/wzz6423/zshell/commit/59c133bb05e0bbf4897074e79dd693a6f6066443) |
| Editable agent context draft | Collect terminal selections and command output into a project-owned draft. Review and edit it, then copy and focus an explicitly chosen local agent; it does not inject text or submit a prompt. | [c6941a7](https://github.com/wzz6423/zshell/commit/c6941a713697a15d719ab8fb9a8c62ccaeaad1ae) |

## Automation surfaces

| Capability | Behavior | Source |
| --- | --- | --- |
| Wait for pane command result | Run and wait for a task in the same project, returning its exit result and bounded output snapshot. Timeout does not cancel the task; cross-project and unsupported-shell access are rejected. | [1495973](https://github.com/wzz6423/zshell/commit/1495973d3bde1f8a9c6c1e4172ea82cd85a56138) |
| Read project metadata over MCP | Expose read-only project and launching-terminal metadata through the calling terminal's scoped MCP connection. | [0dcf91a](https://github.com/wzz6423/zshell/commit/0dcf91ac1b3a5d3a8640b89eec4754e4b302c713) |
| Follow project events | Stream future pane, session, focus, agent and command events for the calling terminal's project and window. Subscriptions retain that original scope. | [8d2ccd3](https://github.com/wzz6423/zshell/commit/8d2ccd324e5d13235ff3b88d7cf039e1cd375e20) |
| Retain finite Bash command results | Collect results for finite automation tasks in compatible original local Bash sessions. Ordinary manually entered commands keep their native behavior; unsupported shell and input states conservatively disable dispatch. | [f01afaf](https://github.com/wzz6423/zshell/commit/f01afaff01b3f477fc8f05714d507f616e01d066) |
| Account usage controls | Usage collection is optional, with separate Claude Code and Codex switches. Disabling a provider cancels reads and prevents its reports being written. | [81fb231](https://github.com/wzz6423/zshell/commit/81fb2310ef0fb6ee2ff4976e6b1b7702410148fe) |
