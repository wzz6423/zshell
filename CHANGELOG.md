# Changelog

All notable changes to zshell. This file is the **source of truth for the release
notes shown in the in-app updater**: [`mac/scripts/release.ts`](mac/scripts/release.ts)
extracts the section whose heading matches the version being released
(`MARKETING_VERSION`) and publishes it next to the update, so Sparkle shows it in
the update prompt.

Format follows [Keep a Changelog](https://keepachangelog.com). Add a new
`## [<version>]` section at the top for each release, matching the version you
set in the Xcode project.

Write release notes for the final product users receive, not the development
history. When a feature is still unreleased, fold its fixes and refinements into
the original feature bullet instead of adding separate entries for them.

## [0.1.24]

### Added

- Find agent sessions across projects in the current window. Preview recent terminal output and insert or send a reply to a local or remote agent without leaving the agent list.
- Add review notes to an Agent Context Draft, comment on selected code or diff lines, and insert or send the draft to a local or remote agent.
- Review individual agent turns in a local repository. Revert the remaining changes from one turn while keeping later edits where the original context still matches.
- Stage, unstage, or discard individual hunks in the diff viewer.
- Create named stashes with optional untracked files, inspect their diffs, and apply, pop, or drop a selected stash.
- Create a branch from a past commit, cherry-pick a commit, or revert it from local Git history.
- Search local file contents with regular expressions, whole words, and file name patterns that include or exclude results.
- Open a local development server from the project header when Zshell detects its port.
- Zoom individual browser tabs, open Web Inspector, and filter console messages. Add page elements, selected text, or console logs to an agent draft, or read the console with `zshell +browser console`.
- Broadcast typing, control keys, and approved pastes to writable terminal panes in the same tab.
- Keep a workspace window on top, dim inactive splits, or briefly highlight the focused pane.

### Changed

- Hidden terminals pause drawing after five minutes while their shells keep running and collecting output.
- Load large remote session lists and agent histories in pages on compatible hosts.
- Drag the selector to preview themes and Dock icons. Settings now shows illustrated language transitions and an animated update header, with slimmer scrollbars across the workspace.
- Keep file search responsive in large projects and reduce the work needed to highlight code and refresh terminal hints.

### Fixed

- Keep the configured `TERM` in Ghostty and restore terminal history with the current background color.
- Handle pasted escape sequences safely in Alacritty and prevent crashes when reading selections.
- Keep saved SSH authentication active in the file tree and Git panel, and refresh remote image previews when files change.
- Detect exited terminal sessions and release their resources even when their panes are hidden.
- Open the correct file from expanded commits and keep Git history aligned during fast scrolling.
- Stop recording shortcuts when the recorder loses focus and scroll to the correct shortcut in Settings search results.

## [0.1.23]

### Added

- Sort local and shared remote processes by CPU usage, memory, or name in the Info panel.
- Add selected text from a local source file to the project's Agent Context Draft with its relative path and line numbers, including unsaved edits.
- Choose whether to confirm before closing terminal panes or tabs containing terminals, including panes in Quick Terminal.

### Changed

- After an update, a brief notice above the project sidebar toolbar opens the release notes without covering the workspace.

### Fixed

- Show each change once in Feedback & Updates, without extra bullets, section headings, or installation instructions when a new release first appears.
- Keep Git history lines from bending back at the top edge during scrolling, including when commit files are expanded.

## [0.1.22]

### Added

- Rotate panes forward or backward without moving split dividers, including in Quick Terminal.
- Copy a file or folder path relative to the current file-tree root in local and SSH projects.
- Search file contents within a selected local folder and its subfolders.
- Press Command-F in a browser pane to find text on the page and jump between matches.
- Press Control-G in the source editor to go to a line, including in unsaved or read-only text.

### Changed

- Apply consistent scroll-edge motion across project, Info, Files, search, and Git sidebar content.
- Use Liquid Glass for settings pickers, shortcut recorders, and the GitHub Star button on macOS 26 or later.
- Align browser settings actions to the upper-left of their group, with wrapping
  at narrow window widths.
- Group feedback links, update settings, and version status together, with a
  GitHub Star action beside the page title and release notes below.
- Show the last update-check time when the page returns to its idle state.
- Reduce background work in inactive terminals and speed up recovery of large editor drafts.

### Fixed

- Keep the right sidebar and its selected tab colors aligned with dark appearance during redraws.
- Keep the Git history graph connected while its rows animate at scroll edges, including expanded files.
- Keep cleared scrollback out of restored sessions and prevent a blank Quick Terminal on reopen.
- Improve the contrast of selected text in Alacritty and keep shell punctuation out of URL hints.
- Discard queued input after a remote terminal write times out so it cannot replay on reconnect.
- Preserve changes to Unicode normalization in files, diffs and recovered drafts. Keep leading characters in UTF-8 files with a byte order mark.
- Keep drafts recoverable after reloading a file during a save conflict and prevent false conflicts when saving large edits again.
- Refresh open diffs after staging new files and show the correct changes for paths starting with a Git stage number and a colon.
- Detect file name collisions during batch imports on case-insensitive APFS volumes and allow imported files to replace existing files on HFS+.
- Include editable regions in browser automation snapshots even when a page uses plain-text editing.
- Accept trailing comments on TOML section headers in settings files.
- Let the workspace search shortcut reopen the search field while it is closing.

## [0.1.21]

### Added

- Enable or disable workspace features and the command palette, and customize
  command shortcuts in a categorized Settings catalog.
- Reorder tabs from the keyboard, return to the last active pane, and swap the
  focused pane with its nearest neighbor in any direction.
- Navigate between command outputs with keyboard shortcuts, copy the latest
  completed command output, and paste a terminal selection without changing
  the clipboard.
- Enable Secure Keyboard Entry to prevent other apps from observing terminal
  input while a terminal has focus.
- Change terminal font size for an individual pane.
- Choose whether to confirm keeping or removing an associated Git worktree
  when closing its tab.
- Check, download, and restart for updates inline in Settings, with progress
  and paginated release history. On macOS 26 or later, installed language
  models can translate release notes into the selected app language.

### Changed

- Give the update check and restart actions a continuous perimeter glow that
  respects Reduce Motion.
- Reduce background Git refresh work and repeated terminal text layout to
  keep workspaces responsive.

### Fixed

- Keep retained Git diffs accurate after staged renames and file replacements,
  and bind pull request reviews to the content displayed.
- Preserve project and working-directory context when extracting a terminal
  pane, and restore keyboard focus to Markdown previews.
- Keep host-owned remote sessions accessible after removing their project,
  and handle large terminal snapshots and exited remote shells reliably.
- Exclude zsh prompt marks from copied terminal output.

## [0.1.20]

### Added

- Search sidebar projects and tabs by name, then switch directly to the result.
- Navigate terminal output and scrollback, select text, and copy it with the
  keyboard in Copy Mode on Ghostty, Alacritty, and Quick Terminal.
- See individual checks for the current GitHub pull request in the Git panel
  and open their runs on GitHub.
- Set up terminal notifications for matching local command output in
  `config.toml`.
- Review and approve a repository's setup command before running it once in a
  new worktree session.
- Read pane and agent metadata from the originating project through the local,
  read-only `zshell +mcp` server.
- Add selected lines from a local Git diff to the project's editable agent
  context draft, with the file path, version, and line range.
- Jump to the newest unread terminal notification whose pane is available and
  mark that notification as read.
- Jump between change blocks in a text diff from the toolbar in Unified and
  Split views.

### Changed

- Open command history from the terminal session toolbar.

### Fixed

- Give new Quick Terminal workspaces their own starting directory (home or the
  configured custom directory) while keeping the shell and working directory in
  reuse mode when hidden.
- Preserve project tabs and the selected tab when their persistent PTY daemon
  stops unexpectedly, while still closing tabs on normal shell exits, so
  disconnected tabs can be rebuilt from their saved directories on relaunch.

## [0.1.19]

### Added

- Sort projects and tabs independently by how often you select them. Switch back
  to manual order at any time in General settings.
- Mute a project's terminal and completion notifications from the sidebar,
  while preserving notification history and agent attention alerts across restarts.
- Arm a one-time completion notification for the next command in a local zsh
  pane, with an armed indicator and cancellation from the Terminal menu.
- Search named hosts from your SSH configuration and choose an alias when
  creating or editing a saved SSH project.
- Collect terminal selections and command output in an editable, multiline
  agent context draft per project, then copy it and focus a local agent for
  manual review and paste without submitting terminal input.
- Bookmark command blocks and return to their output from the Terminal menu
  for the current session, including read-only panes and Quick Terminal.
- Quick commands support text and dropdown parameters with saved defaults and
  a command preview before inserting or running them in the original terminal.
- Retain automation command results, exit status and duration in original local
  Bash sessions with compatible prompt hooks.
- Preview, edit, and locally redact suspected secrets before copying selected
  terminal text, copying a command's output, or saving retained terminal output.

### Fixed

- Place bulk tool actions beside the recommendation count and browser actions
  beside their filter status, access address, or TLS fingerprint.
- Vertically center settings titles beside their icons when no description is shown.
- Remember a project's last local shell directory when opening its next session,
  including after a relaunch.
- Keep shells in the installed app running when quitting a Debug build launched
  from one of its terminals.
- Keep Alacritty responsive while programs redraw progress and shell prompts.
- Load TOML settings with Windows line endings or a UTF-8 byte-order mark.
- Keep terminal titles with multibyte characters intact in remote sessions,
  including when reconnecting to a shared Codex session.
- Keep distinct browser profiles, Git refs, and saved hosts selectable when
  their menu labels match.
- Center the Git panel's sync icon beside the button label and commit counts.

## [0.1.18]

### Added

- Per-pane **Read Only** mode prevents terminal input while output, selection,
  copy, search, and scrollback stay available. Unlock from the pane or Terminal
  menu; drafts and queued prompts are preserved on both backends and Quick Terminal.
- Copy commands, output, or complete command blocks from the terminal context
  menu, select a command's output, and insert a command into an empty zsh prompt
  for editing with either terminal backend.
- Save the current terminal's retained output as a UTF-8 text file from the
  Terminal menu or context menu with either terminal backend.
- Review macOS permission status in Settings, request access, and open the
  corresponding System Settings page. A draggable app helper makes it easier
  to add Zshell to supported permission lists.

### Fixed

- Prevent input typed while a new zsh terminal is starting from leaving
  duplicate characters above its first prompt.
- Keep Alacritty terminals responsive during large compiler output and other
  commands that scroll through terminal history.
- Keep action icons centered in the file tree, Git panel, workspace controls,
  search panel, session information, and Quick Terminal at every interface scale.
- Align settings row icons with the top of their titles, including rows with
  multiline descriptions.
- Stop background jobs when closing local terminal sessions.
- Close remote browser relay connections when the SSH connection ends.
- Recover file preview tabs when their files disappear, with actions to retry
  or close the unavailable preview.
- Refresh file tree hover actions after scrolling.
- Keep file-content search from blocking on named pipes or reading devices.

## [0.1.17]

### Changed

- Run Universal and Apple Silicon installations natively on Apple silicon,
  while Intel installations can still update to the native Apple Silicon package.
- Use concise labels for browser data import and extension management in Settings.

### Fixed

- Keep GitHub pull request status stable during background Git activity and
  align upstream tracking indicators in the Git panel.

## [0.1.16]

### Added

- Upload files dropped onto remote terminals and paste PNG, TIFF, JPEG, GIF and
  WebP clipboard images as remote PNG paths. Control automatic uploads in
  Settings, or choose Upload Files… from the remote terminal menu.
- Access this Mac’s terminal panes from a paired browser over a private LAN
  or Tailscale HTTPS connection, with live output, shared input, reconnect,
  and client revocation in Settings.
- Customize local agent command recognition and screen rules from Settings,
  with independent screen-inference controls and portable `agents.toml` files.
- Wrap long diff lines to the pane width from the diff toolbar or Editor
  settings, including split layouts, editable changes, and PR comments.
- Open remote project files over SSH and create, rename, recoverably delete,
  and save text with conflict checks. Control remote changes in Editor settings.
  Operations that the host's existing system tools cannot perform safely remain disabled.
- Choose theme-colored terminal padding, automatic edge-color extension, or
  extension on every edge from Appearance settings with either terminal backend.
- Close a split pane from its header and create sessions by double-clicking
  empty project-sidebar space. The double-click action can be disabled in Settings.
- Set the terminal type (`TERM`) in `config.toml` for new local and remote
  sessions while open and preserved shells keep their original identity.
- Recover unsaved file and editable diff drafts after an unexpected exit,
  keeping their original save protection, selection and layout. Manage private
  local backups from File or Editor settings, or turn automatic recovery off.
- Adjust mouse wheel and trackpad scrolling speeds independently in Settings,
  with immediate updates in both terminal backends.
- Choose whether a terminal right-click opens the context menu, pastes, or
  copies selected text and otherwise pastes. Shift-right-click and a keyboard
  menu command keep terminal actions available with either backend.
- Import Finder files and folders into a local project from the File menu or
  by dragging into the file tree. Choose whether to replace or skip existing
  items, cancel an import, or disable drag imports in Editor settings. Items changed by another app are
  preserved when cancellation cannot fully undo the import.
- Adjust terminal column spacing from Appearance settings while keeping glyph
  size, cursor, selection, and keyboard hints aligned on either terminal backend.
- Choose the starting directory for new local sessions and Quick Terminal
  workspaces: current directory, project root, home, or a custom folder.
  Explicit directories, splits, and restored sessions keep their context.
- Configure terminal OpenType features and switch font ligatures on or off from
  Appearance settings, with immediate updates in both terminal backends.
- Keep the Mac awake while Zshell is running or while a local agent works in
  any terminal pane. Choose the mode from Settings or the application menu;
  displays and manual sleep keep following macOS settings.
- Set a minimum terminal text contrast in Appearance settings, with immediate
  updates in both terminal backends. A ratio of 1 preserves original colors.
- Control the Prompt Queue from Terminal settings. Send entries manually or
  enable automatic dispatch when the original zsh shell returns to an empty
  prompt; turning the queue off stops pending sends and keeps its entries.

### Changed

- Group project and tab commands under Window, browser tools under View, and
  agent and notification tools under Terminal to keep the menu bar compact.
- Use clearer native settings controls, colored category icons, and a single
  Browser category for browser panes and paired terminal access.
- Reduce idle terminal rendering by redrawing only the blinking cursor.
- Bound preview image loading, file-content matches, and large commit file
  lists to keep project inspection responsive.

### Fixed

- Keep emoji, combining accents and joined characters visible while composing
  text with an input method on the Ghostty terminal backend.
- Detect external changes before saving file and editable diff drafts. Compare
  versions, reload, keep the draft, or explicitly overwrite; save conflict
  protection can be disabled in Editor settings.
- Preserve shell history when quitting while a terminal application is active,
  and clean up jobs when a persistent shell exits.
- Restore file-content search result rows and prevent new files from
  overwriting existing paths.
- Keep Git branch names and commit history accurate when tags share references
  or messages contain control characters.
- Restore reliable Ghostty initialization and rendering on newer macOS systems.

## [0.1.15]

### Changed

- Refresh local project files in the background and reduce Git panel and review
  refresh work to keep large repositories responsive.

### Fixed

- Ask to save unsaved file and diff edits before closing panes, projects or
  workspace windows, or quitting. Cancelling or a failed save keeps the
  affected workspace open.
- Refresh visible SSH directories to show files changed outside Zshell, and
  restore local file operations when switching from a remote project.
- Keep Git change details accurate and end stalled commands when their timeout
  expires, including commands with lingering child processes.
- Keep Alacritty text rendering stable during rapid output and recover visible
  characters after long sessions without unbounded glyph cache growth.
- Use the configured cursor immediately when reopening a preserved shell
  session, including sessions kept running through an app update.

## [0.1.14]

### Added

- Install compatible local WebExtensions from a directory or ZIP in browser
  panes. Review permissions, manage extensions, and open their actions and
  options while keeping remote project data separate.
- Reply to GitHub pull request discussions beside their diffs, resolve or reopen
  threads, and submit a comment, approval, or change request for the displayed
  commit. Failed submissions keep their drafts, and uncertain results require
  checking GitHub before retrying.

### Fixed

- Restore idle Agent status after a confirmed user interruption in local and
  supported remote terminals.
- Load a file's pull request review comments even when unrelated files exceed
  the review size limits.

## [0.1.13]

### Changed

- Delete local branches with unmerged commits from the Git panel after
  confirmation. Zshell keeps a recovery reference for the branch's commits and
  stashes local changes, including untracked files, before deletion.

### Fixed

- Keep Git section counts readable and show tag badges ahead of branch names
  in the commit list, with all references available on hover.

## [0.1.12]

### Added

- Search saved command history by command or directory, inspect execution time,
  duration and exit status, and return to the original terminal output. Copy a
  command or insert it into an empty prompt without running it.
- Complete zsh commands, arguments and paths with inline suggestions and a
  keyboard-controlled candidate menu in new local and supported remote shells.
- Use keyboard hints to copy or open paths, URLs and other visible terminal
  text on either terminal backend.
- Automatically apply terminal profiles by host, user, directory and foreground
  program, or select a profile manually for a pane.
- Save, edit and share workspace templates containing tabs, splits, terminal
  startup commands and browser pages. Apply local or saved remote-host templates
  to create fresh workspaces.
- Fork saved Codex, Claude Code, OpenCode and Pi conversations into independent
  new panes with their native context, locally or on supported remote hosts.
- Import Chrome and Firefox cookies, history and session tabs, with a preview,
  browser data access controls and project-specific remote browser storage.
- Browse persistent terminal and Agent notification history, filter unread,
  failed or pending items, and return to the pane that emitted a notification.
- Show the current branch's GitHub pull request number and status in the Git
  panel, open its page, and read review comments beside the corresponding diff.
- Add an optional Git proxy under Settings → General for Git panel actions,
  pull request status and Git in newly opened terminals.
- Show the processes running in a shared remote session in the Info panel.
- Preview a remote project's localhost development pages through SSH in its
  browser panes, including their local resources and connections.

### Changed

- Group feature switches and management actions in Settings for Quick Terminal,
  command history, hints, profiles, templates, browser import, pull requests and
  Agent notifications.

### Fixed

- Use a consistent compact switch size throughout Settings.
- Return keyboard focus to the previous pane when the command palette opened
  over the agent palette is closed.
- Stop the menu bar from flickering while Zshell is in front, and keep the
  Terminal menu before Window and Help.
- Preserve symbolic links and update their targets when saving in the editor.
- Restore the configured cursor when a terminal program returns to the shell,
  including Alacritty sessions restored from the background.
- Restore the architecture-specific downloads and Gitee mirror links on the
  website.
- Recover unhealthy shared remote connections after wake without restarting
  their jobs, and let exited remote sessions make room for new ones.
- Recover the zsh prompt after the current directory is removed.

## [0.1.11]

### Added

- Optionally keep local shells, agents, and development servers running after
  quitting Zshell, then reconnect to their original terminal state on reopening.
  Use Quit and End All Sessions to stop all background work.
- Share host-owned terminal sessions over SSH or Tailscale and reconnect after
  the client quits or loses its connection. Manage connections, server installation,
  Mac sharing, and input control in the app, with remote hosts on macOS or Linux.
- Keep Quick Terminal workspaces with split panes and running jobs between
  openings, or choose a fresh workspace each time.
- Choose Dock only, Dock and menu bar, or menu bar only. In menu bar modes,
  closing the last workspace window keeps its terminals available when reopened.
- Manage branches and Git worktrees from the Git panel, create terminal sessions
  in isolated worktrees, and choose whether to keep or safely remove the checkout
  when closing. Manage sessions from an external terminal with `zshell +session`.
- Search, archive, and resume saved Claude Code, Codex, Pi, and OpenCode
  conversations after closing their panes or restarting Zshell. Follow remote
  Agent activity and resume saved conversations on their original host.
- Track each Codex conversation in its own pane when multiple terminals share
  an app-server daemon, and resume the verified conversation in the correct pane.
- See Agent progress, waiting reasons, and subtasks from supported integrations
  or explicit program reports.
- Review changes from an Agent's latest turn, all uncommitted changes, or a
  branch. Keep or revert individual text hunks from the latest turn without
  changing the staging area.
- Inspect and operate project browser panes through the CLI, capture background
  pages, evaluate page scripts, and save or restore site cookies and local storage.
- Block browser ads and trackers with EasyList and EasyPrivacy, and manage
  filter lists and custom ABP subscriptions in Browser settings.
- Run commands in background panes and wait for each task's exit status,
  duration, and saved recent output, including waiting again after a timeout.
- Follow live project, pane, Agent, and command events through `zshell +events`.
- Paste clipboard screenshots as private PNG paths in local terminals, and
  upload local files or screenshots when pasting into remote terminals on either
  backend.
- Optionally focus terminal panes by moving the mouse into them, including
  Quick Terminal.
- Apply external configuration edits while Zshell is running, preserve linked
  dotfiles and their permissions when saving, and use the login shell's SSH
  agent when launching from the Dock or Finder.
- Let terminal programs request camera access and permission to control other
  apps, with localized macOS permission prompts.

### Changed

- Find settings through a searchable sidebar, grouped cards, navigation history,
  and appearance previews.
- Enable Vim command hints, terminal history restoration, failed-command
  notifications, and automatic update downloads by default for new
  configurations, while preserving existing choices.
- Refresh the website, documentation, and changelog with a shared appearance,
  persistent theme controls, and a particle background that respects reduced
  motion.

## [0.1.10]

### Fixed

- Harden document loading in the built-in diff viewer.

## [0.1.9]

### Added

- Show the current app version in the bottom-left corner of the Settings sidebar.

### Changed

- Use a bar cursor by default when no cursor shape is configured, while keeping
  existing cursor preferences.

### Fixed

- Restore input selection editing in zsh and Claude Code on both terminal
  backends, including typing before releasing the mouse and clearing stale
  selection highlights.

## [0.1.8]

### Added

- Offer 17 languages in the macOS app and website, with in-app language changes
  keeping active terminal sessions running.
- Choose automatic installation separately from automatic downloads, with an
  opt-in to install prepared updates and restart Zshell automatically.
- Open available updates from an indicator in the project sidebar.

## [0.1.7]

### Added

- Enable searchable, mode-aware Vim command hints in the session info panel,
  with English, Simplified Chinese, and Japanese descriptions for local and SSH
  sessions on both terminal backends.
- Block Zshell shortcuts for an individual pane so foreground terminal
  applications can handle those commands.

### Changed

- Apply language changes immediately across the app without restarting active
  terminal sessions.

### Fixed

- Edit Claude Code input reliably on both terminal backends: click to position
  the caret, replace selected text by typing or pasting, and preserve edits
  through terminal redraws.
- Prevent duplicate voice insertion into terminal input.
- Keep remote project details and Vim command hints usable in narrow sidebars.

## [0.1.6]

### Fixed

- Show complete session names in the scrollable tab strip, and place the
  ellipsis at the end of project names that do not fit in the sidebar.

## [0.1.5]

### Added

- Choose whether Zshell downloads and installs updates automatically in Settings.

### Changed

- Prefer Gitee for updates in mainland China and GitHub elsewhere, with the other
  source available as a fallback.
- Recommend Zisla in the desktop application list instead of Zshell itself.

## [0.1.4]

### Added

- Browse recommended development tools in Settings, install or update them
  individually or in batches, and automatically check for available updates.
- Search file contents within a project or across open projects, and preview
  Markdown files directly in the editor.
- Use Quick Launch to save, group, and run frequent commands or SSH connections
  in fresh projects, including from the `zshell` command line.
- Open remote SSH projects with saved connection authentication, and organize
  local or remote projects with reorderable sidebar groups and Finder folder
  drops.
- Review repository changes from the Git panel, and use a built-in terminal
  multiplexer, prompt queue, and long-command notifications to manage active
  terminal work.
- Manage sessions more directly with tab renaming, color markers, pinning,
  reopening, grouping, and moves between compatible projects or windows while
  preserving their running terminals and split layouts.
- Customize the interface and terminal with appearance scaling, alternate app
  icons, settings import and export, remapped shortcuts, startup programs,
  environment setup, quick commands, terminal themes, opacity, and blur.
- Monitor agent usage and limits from the workspace while keeping agent work
  visible alongside files, diffs, and terminals.
- Make copying terminal selections configurable from Terminal settings.

### Fixed

- Terminal links now recognize web addresses without a scheme, including
  `www.baidu.com`, `baidu.com/docs`, and `localhost:3000`, so Command-click
  and the context menu open them like `https://` links. Ordinary dotted words such as
  file names still stay plain text.
- Improve terminal interaction across both backends, including mouse-aware
  applications, selection autoscrolling, IME composition, text metrics, and
  first-pane mounting.
- Restore reliable sidebar grouping, tab scrolling and pane transfers, row
  button actions, workspace sizing, and appearance behavior.
- Reduce unnecessary large-file highlighting and file reload work while keeping
  project views accurate after terminal directory changes.

## [0.1.3]

### Added

- Browse every Git worktree with its branch and checkout path in the Git panel,
  then open a selected checkout in a new terminal tab.

## [0.1.2]

### Fixed

- Git status refreshes reliably when the same path appears more than once in a
  repository status result.
- The session strip keeps clear space for the trailing controls without losing
  the header's window-drag area.

## [0.1.0]

### Changed

- Settings is now a sidebar of categories — General, Appearance, Terminal,
  Editor, Automation, and Updates — in a taller, resizable window that
  remembers its size and position.
- Editor line wrapping, AI agent coordination, and automatic update checks
  start out enabled.
