# Zshell project memory

Start with a symptom in **Fixes** or a user action in **Features**. Follow the short commit link for the original change; use the linked tests and current guides to check whether the same constraints still apply.

| Area | Fixes: symptom → resolution | Features: behavior and limits |
| --- | --- | --- |
| Terminal | [Input, IME, rendering, history and PTYs](bugs/terminal-and-remote.md) | [Shells, commands, selection, notifications and profiles](features/terminal.md) |
| Projects and windows | [Focus, tabs, sidebar, menus and settings](bugs/workspace-and-settings.md) | [Projects, panes, tabs and worktrees](features/workspace.md) |
| Files and Git | [Status, review, search, previews, saves and drafts](bugs/git-and-files.md) | [File tree, editor, diffs and pull requests](features/files-and-git.md) |
| SSH, browsers and agents | [Remote sessions](bugs/terminal-and-remote.md#remote-pty-snapshots-and-daemon-lifecycle), [browser and automation](bugs/browser-and-automation.md) | [Remote access, browser panes, agents and automation](features/remote-and-integrations.md) |
| Settings and delivery | [Build, release, updater, CI and website](bugs/build-release-and-web.md), [macOS test fixtures](bugs/build-release-and-web.md#macos-test-fixtures) | [Settings, languages, updates, website and promo](features/settings-and-site.md) |

## Project notes

- [Product and architecture](project/product-and-architecture.md): baseline workflows, source layout and backend boundaries.
- [Development and verification](project/development-and-verification.md): build entry points, real-window checks, isolated fixtures, cleanup and required memory updates.
- [Decisions and watch points](project/decisions-and-watch-points.md): provenance, external effects of AI settings, mirrors and branch rules.
- [Releases, website and dependencies](project/release-website-and-dependencies.md): update routing, Pages asset paths and which packages are built.
- [Performance and regression lessons](project/performance-and-regressions.md): cache invalidation, sustained load, test failures and fixes outside the `fix` history.

## Coverage and maintenance

The snapshot ends at `main` commit `b9d7d76` (2026-12-13). The indexes and linked project notes cite all **177 `fix`** and **143 `feat`** commits on its first-parent history, including subjects without a scope. Multiple commits can address one defect or implement one feature. See the [changelog](../CHANGELOG.md) for release boundaries.

To extend the snapshot, inspect the first-parent changes since that commit. Record the symptom and actual resolution or the capability and its limits in the appropriate module. Use a full commit URL with a short label, link a relevant regression or guide, and update the cutoff and counts together. Keep unmerged proposals, private transcripts, local paths and credentials out of this archive. Use the [user guides](../web/content/docs/index.mdx) for current behavior and the [contribution guide](../CONTRIBUTING.md) for policy.
