# Product and architecture

Zshell keeps a terminal session in view while a developer inspects files, reviews changes and supervises jobs. Prefer explicit scope and inspectable outcomes, including at narrow widths and with keyboard navigation or reduced motion. See [PRODUCT.md](../../PRODUCT.md).

## Baseline workflows

Several workflows predate the `feat` index. Start from the user action rather than assuming every capability has a dedicated feature commit.

| Starting point | What to distinguish |
| --- | --- |
| [Projects](../../web/content/docs/projects.mdx) and [panes](../../web/content/docs/panes.mdx) | A project contains tabs. A tab can split into panes. Focus, split geometry and zoom can change independently of a running terminal's process. |
| [Session Info](../../web/content/docs/session-info.mdx) | The project directory and the shell's current directory can differ. Local process and listening-port information is not equivalent to what a plain SSH connection or shared host reports. |
| [Terminals](../../web/content/docs/terminal.mdx) and [remote sessions](../../web/content/docs/remote-sessions.mdx) | A restored screen is not evidence of a live process. Distinguish retained output, local PTY reattachment, a remote session and a resumed agent conversation. |
| [Files](../../web/content/docs/files.mdx) and [Git](../../web/content/docs/git.mdx) | Opening, editing, saving, staging and marking reviewed are separate operations. A review is meaningful only for the content that was displayed. |
| [Browser](../../web/content/docs/browser.mdx) and [automation](../../web/content/docs/automation.mdx) | The selected project determines which host and data an action addresses. A pane or project switch must not silently retarget a pending action. |

## Where changes belong

- [macOS app](../../mac/zshell): new views use AppKit. Migrate materially changed legacy SwiftUI views instead of expanding them. [TerminalBackend](../../mac/zshell/TerminalBackend.swift) selects Ghostty or Alacritty. Use `TerminalBackendSurface` and `TerminalBackendEvents` for shared pane behavior; check both implementations.
- [Remote server](../../remote/README.md): host-owned sessions and protocol. [Vendor inventory](../../mac/Vendor/DEPENDENCIES.md): versions and local patches. The [architecture guide](../../skills/zshell-app-development/references/architecture.md) maps the modules.
- [Website](../../web/README.md): user guides and static site. [Promo](../../promo): separate launch film project. These have their own package manifests and lockfiles.
- [Repository guidance](../../AGENTS.md) is the tracked entry point, [not a second tool-specific copy](https://github.com/wzz6423/zshell/commit/f4179857ec4969b093a0cf06aa44c5d37f25e320). [Development](../../skills/zshell-app-development/SKILL.md) and [release](../../skills/zshell-release/SKILL.md) workflows are for maintainers; the [bundled automation skill](../../mac/zshell/Skills/zshell-automation/SKILL.md) ships with the app.
