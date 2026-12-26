# Files, editing and Git

See the [files and editor guide](../../web/content/docs/files.mdx) and [Git guide](../../web/content/docs/git.mdx) for current behavior.

## Find and open project files

| Capability | Behavior | Source |
| --- | --- | --- |
| File tree and Finder handoff | Browse the selected project. Click to open in the editor; Command-click or a menu action opens in the macOS default app. | [5d5acb6](https://github.com/wzz6423/zshell/commit/5d5acb6338b122191beb619af9f3f53b55530b90) |
| File-content search | Search literal text in local project files, with case matching and result navigation to the editor. | [b9ad943](https://github.com/wzz6423/zshell/commit/b9ad943e1a61ae2176dcd0806d00eb1ceda82e95) |
| Find in Folder | Limit content search to a local folder and its descendants. Results stay relative to the project. Reopen the main search to search the whole project. | [4657f1c](https://github.com/wzz6423/zshell/commit/4657f1cf34ac6ff971e8d93fdc70a9a7a694858f) |
| Palette file search | Search file names across local projects open in the current window, alongside commands and sessions. | [045c4f7](https://github.com/wzz6423/zshell/commit/045c4f7e4911d73b172106a44dd1913ec26081b4) |
| Copy Relative Path | Copy a file or folder path relative to the current local or SSH tree root. A menu opened against a previous project or root cannot supply a stale path. | [80ce9d8](https://github.com/wzz6423/zshell/commit/80ce9d8be6e4f9d8af40fdbf09d5ce176334838a) |
| Finder imports | Copy selected files or folders through the File menu or Finder drop. Originals stay in place. Replacing a folder replaces it rather than merging contents. | [8f990f8](https://github.com/wzz6423/zshell/commit/8f990f81f1335bf24ea970f01514ee90b5c30874) |
| Remote file operations | Browse and optionally create, rename, move to remote trash, restore or edit UTF-8 files on the SSH host. Remote writes check project scope, file type, size and conflicts. Only tools already installed on the host are used. | [d8f930f](https://github.com/wzz6423/zshell/commit/d8f930f255d703e5b303c372c773357d0f7c4328) |
| External editor | Choose the configured macOS default app, VS Code, Zed or Cursor for local files and folders. | [d7b993a](https://github.com/wzz6423/zshell/commit/d7b993a5078a4cb38e6e42d41d117712faf61b69) |

## Editor and diffs

| Capability | Behavior | Source |
| --- | --- | --- |
| Preview and pinned editor tabs | Ordinary file selection reuses a preview tab; edits, custom names and splits promote it to a pinned tab. Explicit opens can use pinned tabs. | [2cc5cc6](https://github.com/wzz6423/zshell/commit/2cc5cc661eeaaee4e2881ff900f6f3e1eb1b16a6) |
| Markdown preview | Read rendered Markdown in the file pane, switch to source and back, and keep edits and undo history during the mode change. | [ba8b724](https://github.com/wzz6423/zshell/commit/ba8b72497688d243c0af20116a5187646f05058e) |
| Editor indentation and navigation | Newlines copy leading indentation. Go to Line navigates by one-based source line, including in current unsaved text and read-only source files. | [96d2cc4](https://github.com/wzz6423/zshell/commit/96d2cc44f78c8df2dbb544da28c4dc881a579ebd), [cecdcd8](https://github.com/wzz6423/zshell/commit/cecdcd813c13b838246d7de6fffad3731b4dc54d) |
| Draft recovery | Back up unsaved local editor and editable diff changes across unexpected exits. Recovery opens a draft; it never writes to disk until the user saves. | [d42892b](https://github.com/wzz6423/zshell/commit/d42892bf814f7aaa1e08960ca94a0c05db088630) |
| Diff wrapping | Persist a unified preference for wrapping long diff lines, including historical and editable diffs. | [4e0e12c](https://github.com/wzz6423/zshell/commit/4e0e12c5e1f0ab7b68837e3a46bd2a271678521a) |
| Diff navigation | Move between change blocks in the open text diff. | [574584d](https://github.com/wzz6423/zshell/commit/574584d985749b9ecfbe94eddd254c4be6cd7789) |
| Diff selections for agent drafts | Add selected local diff lines and their path and revision as sources in the current project's Agent Context Draft. Review and send manually. | [d23792f](https://github.com/wzz6423/zshell/commit/d23792f55a3b73ac672e6a19765f4cc1ebe07259) |
| Editor selections for agent drafts | The [source editor](../../web/content/docs/files.mdx#the-editor) adds one local selection from the current buffer with project-relative path and inclusive line numbers. A changed target, selection, text or project root invalidates the menu action. | [#446](https://github.com/wzz6423/zshell/pull/446), [Editor menu](../../mac/zshell/SourceTextEditor.swift), [AppKit checks](../../mac/tests/EditorLineNavigationSurfaceTests.swift) |

## Git review and repository controls

| Capability | Behavior | Source |
| --- | --- | --- |
| Worktree listing | See local branches and Git worktrees in the Git panel. Open a worktree in its own terminal tab; switch to an available branch or create its worktree from the branch list. | [93caad9](https://github.com/wzz6423/zshell/commit/93caad9383db752a1975bef1f291fc500c40ecb1), [630c1ee](https://github.com/wzz6423/zshell/commit/630c1ee270257fadf588cd98c00ce09b06c53922) |
| Change review | Review agent-turn or working-tree changes as files and hunks. Mark exact hunks reviewed or explicitly revert a hunk. Revert refuses stale or unsafe targets, active agent edits and overlapping review turns; it does not stage changes. | [4ec1c2a](https://github.com/wzz6423/zshell/commit/4ec1c2a82eb5ae165c5f0d4ea970a54c3965957b), [a87e0bd](https://github.com/wzz6423/zshell/commit/a87e0bdd271ddca044ca493207dc53adbcefc6ae) |
| Agent turn history and revert | The app keeps the latest 64 finished turns across repositories. Select a local turn to reverse its remaining changes, including kept hunks, while preserving later edits outside uniquely matching context. Revert rejects changed target staging, unsafe files, active or overlapping turns, and changed HEAD or branch. SSH sessions skip local capture. | [#459](https://github.com/wzz6423/zshell/pull/459), [turn review](../../mac/zshell/AgentTurnReview.swift), [transaction tests](../../mac/tests/AgentTurnReviewTests.swift), [lifecycle and AppKit tests](../../mac/tests/AgentConversationHistoryTests.swift), [Git guide](../../web/content/docs/git.mdx#agent-turn-review) |
| Pull request status, proxy and checks | With GitHub CLI available, see the current local branch's pull request in Git, inspect checks for its current commit and optionally route supported Git traffic through a user-configured proxy. Click to open a result or its pull request. | [8f2dc77](https://github.com/wzz6423/zshell/commit/8f2dc771b837001de37e17cc38ca8c9e8439631e), [d906669](https://github.com/wzz6423/zshell/commit/d906669fe8459ae49fadf964e02081604e939b0c), [abf53c7](https://github.com/wzz6423/zshell/commit/abf53c7e7ce233c099bbd0dc24e64133896790ed) |
| Review discussions and submission | Read current pull request review threads beside the relevant diff, reply and resolve or reopen threads when authorized. Submit comment, approval or change request only for the displayed revision. | [58d8169](https://github.com/wzz6423/zshell/commit/58d8169f0e596c21a392012cb10461eca2c215f6) |
| Project controls and review snapshots | Mark files and exact hunks reviewed in a local agent-turn review, or compare an agent turn, uncommitted changes and a branch. Stale, unsafe or unavailable snapshots cannot be reverted. The same workspace update added project-group drag controls and local image previews and diffs. | [b8f7126](https://github.com/wzz6423/zshell/commit/b8f712692f2920c8c6546bd30168483f863a5494) |
