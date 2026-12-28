# Projects, tabs and panes

Product guides cover [projects and sessions](../../web/content/docs/projects.mdx), [splits and panes](../../web/content/docs/panes.mdx), [Quick Launch](../../web/content/docs/quick-launch.mdx) and [worktree sessions](../../web/content/docs/git.mdx).

## Organizing projects

| Capability | Behavior | Source |
| --- | --- | --- |
| Open folders from Finder | Drop a folder in the project sidebar to open it. Dropping an already open folder focuses the existing project. | [0a9b5ec](https://github.com/wzz6423/zshell/commit/0a9b5ec223d35c03e431e353e12079954c6e6a8c) |
| Sidebar groups | Group projects under a plain label or a folder that supplies the starting directory. Moving between groups preserves running shells and explicit directory pins. Removing a group keeps its projects open. | [ed59e17](https://github.com/wzz6423/zshell/commit/ed59e17754b8ddc241ce89f776505f6ea3dcd275) |
| Workspace search | Search project and tab names in this window from the sidebar header. Selecting a result reveals it even inside collapsed groups. Agent Conversation History is in the sidebar footer. | [a8d49d2](https://github.com/wzz6423/zshell/commit/a8d49d2fc81d5b925cfdba1c8b6934df55cbcb76) |
| Color markers | Give projects and tabs distinct markers that survive relaunch. Remove a marker without renaming the item. | [57d83cb](https://github.com/wzz6423/zshell/commit/57d83cbf5b0ada650b06660e43a5e5e14dbccbbe) |
| Usage sorting | Rank projects and tabs independently by selection count. Pinned sections and groups retain their boundaries. Switching sorting off restores manual order. | [8fc418f](https://github.com/wzz6423/zshell/commit/8fc418f46e2f7701c029118b8b1ff5e62a259f2c) |
| Quick Launch | Search saved commands and SSH connections by name, target or group. Each entry opens a fresh project and returns to a shell when it finishes. | [b64a44e](https://github.com/wzz6423/zshell/commit/b64a44e0c2570b29a094823e9ee93593d7a1b025) |
| Workspace templates | Share layouts, directories, startup settings and browser pages as JSON. Import only stores the template. Applying the reviewed template creates fresh sessions under the chosen root or saved remote host. Live processes, agent identities and browser sign-ins stay out of the template. | [269c06c](https://github.com/wzz6423/zshell/commit/269c06c21cdd4e4624af92ee70f55a644e4104d9) |
| Keep Window on Top | Pin any main workspace window independently above other apps via **Window → Keep Window on Top** or the command palette (`toggle-window-always-on-top`, no default shortcut; bindable in **Settings → Shortcuts**). Attached non-sheet child panels synchronize to the host window's level while Quick Terminal stays above at `.statusBar`. Floating level suspends cleanly while entering native full screen and restores automatically on exit; Settings, Quick Terminal, and sheets are excluded. | [always-on-top controller](../../mac/zshell/WindowAlwaysOnTopController.swift), [window presentation](../../mac/zshell/AppWindowPresentation.swift), [always-on-top tests](../../mac/tests/WindowAlwaysOnTopTests.swift), [windows guide](../../web/content/docs/projects.mdx#windows) |

## Tabs and panes

| Capability | Behavior | Source |
| --- | --- | --- |
| Pin tabs | Keep chosen tabs in a separate leading section within their project. Pins survive relaunch. | [1311bb1](https://github.com/wzz6423/zshell/commit/1311bb16f79cf7dc557074efe68a6654a6237ac3) |
| Rename and close gestures | Double-click a tab or project row for inline renaming. A middle click uses the normal close action. | [6c6a30c](https://github.com/wzz6423/zshell/commit/6c6a30c4a95cdd1bc7baaeb074819b1bb3aaad23) |
| Move Tab Left or Right | Menu and palette commands move the selected tab one place within its pinned section, ungrouped section or expanded group. Usage sorting disables manual reordering. | [f55a3a3](https://github.com/wzz6423/zshell/commit/f55a3a3036ae186114a3097a38fd18ccfe5dedfb) |
| Move tabs across projects and windows | Keep the running terminals and split layout when moving a tab between projects with the same local or SSH location. Tabs containing diffs stay in their project. | [87a9b7e](https://github.com/wzz6423/zshell/commit/87a9b7eea245b0d9fa11de3f76e0f33bb7be4305) |
| Reopen Closed Session | Start a fresh shell in a recently closed terminal's directory. The current window remembers up to ten manual closures until quit. Old jobs and splits are excluded. | [0841e36](https://github.com/wzz6423/zshell/commit/0841e36c2235536177b44103683a4220b9913957) |
| Create sessions and close splits | Double-click empty sidebar space to start a session. A split's close button targets that pane even when another pane has focus. Unsaved edits still prompt for a decision. | [d715fbe](https://github.com/wzz6423/zshell/commit/d715fbe8b7deca4811e34a2228877774d9be2976) |
| Confirm terminal closes | Enable `terminal.confirm-close` to confirm manual pane and tab closes, including Quick Terminal. One sheet covers the original terminals in a batch. Existing worktree prompts suffice for worktree-only closes. Shell exit, automation, hiding Quick Terminal and project, window or app teardown bypass this preference. | [Project](../../mac/zshell/Project.swift), [Quick Terminal](../../mac/zshell/GlobalTerminalOverlay.swift), [close checks](../../mac/tests/test_sidebar_session_surfaces.py), [pane guide](../../web/content/docs/panes.mdx) |
| Focus ring | Toggle the active pane's outline and adjust its opacity independently of the split and zoom controls. | [6c356b3](https://github.com/wzz6423/zshell/commit/6c356b3f3d85b5349e761d5f737a992ca5be25be) |
| Focus Last Active Pane | Toggle between the two most recently focused panes in the current tab. Each tab has its own history. Quick Terminal supports the same command. | [eff6be7](https://github.com/wzz6423/zshell/commit/eff6be7959a8a2e388b13f3f2d5d1221d2c73b0f) |
| Swap Pane | Exchange the focused pane with its nearest neighbor in a chosen direction. Focus follows the pane and zoom exits. Split proportions, unsaved edits and running processes remain intact. | [fef6d38](https://github.com/wzz6423/zshell/commit/fef6d3830abe47fd83e3b0418e0d4ffb50bae743) |
| Rotate Panes | With at least two panes, move each pane one slot forward or backward in focus order, wrapping at the ends. Rotation exits zoom but keeps dividers, focus and focus history intact. Quick Terminal supports both directions. | [2ceaba4](https://github.com/wzz6423/zshell/commit/2ceaba41d8b38bf7a245caec3d17423f070752ee), [rotation tests](../../mac/tests/SwapPaneTests.swift) |

## Sessions in Git worktrees

| Capability | Behavior | Source |
| --- | --- | --- |
| New Session in Worktree | Create a local checkout on an existing or new branch. New branches default to the repository's default branch. Splits and restored layouts retain the worktree association. The session CLI also supports creation, inspection and closure. | [2f7ad02](https://github.com/wzz6423/zshell/commit/2f7ad02abc371ca0068cd05ec49dbc2807592327) |
| Approved setup | A new worktree session can run the setup command from the selected commit's `.zshell/worktree.toml` once before shell startup. Review is explicit and Skip Setup is the default. Reopening or splitting does not rerun it. | [da346f4](https://github.com/wzz6423/zshell/commit/da346f44f084a8ea1b74c705fc6fee1ce38734b6) |
| Close and cleanup | Closing keeps the worktree by default. An optional prompt offers removal only for eligible clean, unlocked and unused checkouts with no commits beyond the recorded baseline. Removal preserves the branch. | [40e0079](https://github.com/wzz6423/zshell/commit/40e0079f23201b745c6cddd5076354c1c654eb69) |
