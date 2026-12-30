# Settings, localization and website

## Stable release 0.1.24

Release 0.1.24 adds localized homepage coverage for Git commit and hunk review, browser inspection and local previews, agent turn recovery and cross-project replies, and terminal pane focus controls. The installation guide and download fallback advertise macOS 15.6+, all three architectures, and Gitee packages from v0.1.24.

See [configuration](../../web/content/docs/configuration.mdx), [shortcuts](../../web/content/docs/shortcuts.mdx) and [installation](../../web/content/docs/installation.mdx) for current options and setup.

## Native settings and commands

| Capability | Behavior | Source |
| --- | --- | --- |
| Thin scroll chrome and update artwork | Native AppKit scrollers use a 3-point thumb with their full native drag target. The Settings update page keeps the available release in an animated brushstroke header above paginated history. Live language changes play a staggered `gravity-focus` heading/viewport morph over an archival perforated postage-stamp card, rotating 391 regional landmark illustrations (23 per language) and 12 regional transit vehicles (`SettingsArtwork/LanguageTransit/`) with grounded rail/road/sea motion, airborne aircraft/balloons, RTL mirroring without double-flip, and static Reduce Motion framing. `SettingsArtworkTests.swift` covers the packaged landmarks and transit sprites, rotation, pure motion/stamp geometry, pixel orientation, RTL gradient masking, accessibility motion settings, and isolated update preview. Window-rendered motion still needs an interactive Debug-app check. | [ScrollEdgeMotion](../../mac/zshell/ScrollEdgeMotion.swift), [SettingsLanguageScenery](../../mac/zshell/Settings/SettingsLanguageScenery.swift), [SettingsReleaseHeader](../../mac/zshell/Settings/SettingsReleaseHeader.swift), [settings artwork test](../../mac/tests/SettingsArtworkTests.swift), [Zisla notice](../../mac/zshell/ThirdPartyNotices/Zisla.txt), [Draft PR](https://github.com/wzz6423/zshell/pull/467) |
| Searchable settings cards | Organize settings into grouped native panels and cards, with back/forward navigation and search across names, descriptions, shortcuts and config keys. | [7f93cb6](https://github.com/wzz6423/zshell/commit/7f93cb6d2b142db53a7c125470e36036a4d047ea) |
| Export and import settings | Export current TOML settings. Validate an import with the app's configuration reader, confirm replacement and retain a backup of the existing file. Language and workspace environment settings remain separate. | [002393a](https://github.com/wzz6423/zshell/commit/002393af014064eb544bab5ef61a19a5bb9b5a0b) |
| Shortcut remapping, feature switches and palette controls | Assign and restore bindings for core commands. Settings controls let users disable workspace commands while retaining their configured bindings. The command palette has an independent enable switch and is on by default. | [bb3e58d](https://github.com/wzz6423/zshell/commit/bb3e58d09e29bbb7d16c359bbfee5e4232f174ba), [e1aa87c](https://github.com/wzz6423/zshell/commit/e1aa87c55f71f6d775e17ca2d831e98a5c1dc3b5), [b426c7e](https://github.com/wzz6423/zshell/commit/b426c7ea0e80a28c8ba1403ce02b722dd0d8c387) |
| Permissions page | See and request macOS permissions used by Zshell or terminal applications, and open the relevant System Settings pane. macOS consent remains explicit. | [488e835](https://github.com/wzz6423/zshell/commit/488e835c94aaf9e4f2655c9f7bf1d696aaadf299), [7947635](https://github.com/wzz6423/zshell/commit/7947635f41d7194b7c72af11e8d2087faa5f23bc) |
| App presence | Choose Dock, Dock plus menu bar, or menu-bar-only presence. Hiding the last workspace window in a menu-bar mode keeps that window and its processes available to reopen. | [a32a345](https://github.com/wzz6423/zshell/commit/a32a345f476a8c9ee5fa91be541e5c9ce9422b86) |
| Alternate app icons and version display | Switch among default, light and dark icons. The Settings sidebar also displays the running app version. | [ed9d8f6](https://github.com/wzz6423/zshell/commit/ed9d8f694ff8830523d8d5db9277ba205b8f6791), [a3e70c5](https://github.com/wzz6423/zshell/commit/a3e70c512718a736da9a8a7c0a46ba5c9960dfa8) |
| Tool recommendations | Inspect installed and available versions, choose individual or batch installs, and update Homebrew-managed tools individually or together. | [e074537](https://github.com/wzz6423/zshell/commit/e074537c944c89ae146c99dd76374c8aa32d4014) |

## Appearance, language and update history

| Capability | Behavior | Source |
| --- | --- | --- |
| Interface scale | Adjust the scale of app controls and sidebars without changing terminal, editor or diff font sizes. | [c43d554](https://github.com/wzz6423/zshell/commit/c43d55492292cce3eca0d7174e703aa5f0bc2ed8) |
| Draggable appearance lens | Drag across System, Light, and Dark (Theme) or Default, Light, and Dark (Dock icon) in Settings → Appearance to lift a chromatic Liquid Glass lens over the previews and titles (AppKit, Metal, and Core Animation), committing only on release, refreshing the snapshot when selection styling updates, and respecting Reduce Motion and Reduce Transparency. | [SettingsThemePicker](../../mac/zshell/Settings/SettingsThemePicker.swift), [SettingsApplicationIconPicker](../../mac/zshell/Settings/SettingsApplicationIconPicker.swift), [SettingsCardPicker](../../mac/zshell/Settings/SettingsCardButton.swift), [SettingsDraggableGlassLens](../../mac/zshell/Settings/SettingsDraggableGlassLens.swift), [theme picker drag tests](../../mac/tests/test_settings_theme_picker_drag.py) |
| Sidebar text size | Set the sidebar font size across a wider range while preserving the relative hierarchy of its rows and controls. | [48f71cd](https://github.com/wzz6423/zshell/commit/48f71cd3950c0c4eecdfbe2624214a69e5f8b424) |
| Zshell languages | The app and website support 17 languages. In-app language switching without relaunch arrived alongside [Vim command hints](terminal.md#input-and-reuse). | [b595b05](https://github.com/wzz6423/zshell/commit/b595b054d442ea4bfd31ce5b618cd495e7bc2fa1) |
| Inline updater and release history | Present update checking, download, cancellation and restart in Settings, with a paginated release timeline and post-upgrade notice. Update policies and release history live together. | [f1bb29f](https://github.com/wzz6423/zshell/commit/f1bb29f836127188be7b4a9c7baed2811ea0b9ad) |
| Update-control feedback | Animate the update action's perimeter while respecting Reduce Motion and stopping animation when the control or settings window is hidden. | [496178f](https://github.com/wzz6423/zshell/commit/496178f700a46bb1709f086e97f97ab0e7a6880b) |

## Website and product presentation

| Capability | Behavior | Source |
| --- | --- | --- |
| Initial documentation and site refresh | Updated the website layout, documentation and changelog, including the initial expanded English and Chinese product guides. | [673471b](https://github.com/wzz6423/zshell/commit/673471b67ff0aece9f4a7720bd3bb000d7511cdc) |
| Shared monochrome theme | Applied the website's visual system across the homepage, documentation and changelog with persistent theme and language controls. | [67d943c](https://github.com/wzz6423/zshell/commit/67d943c3d076c095d25edc33b10b165ee62cc1cb) |
| Feature film and homepage | Added a product-tour film to the homepage, refreshed feature sections and site assets, and condensed the film for the later release. | [c385ea2](https://github.com/wzz6423/zshell/commit/c385ea2dd711e4bc75b91d6600b4ab2786cdd558), [d17befb](https://github.com/wzz6423/zshell/commit/d17befbfb989f496ea2bb4f8e91c50cfbe2e26f0) |
| Updated launch video | Replaced the website's launch video and poster; a later revision refined motion and exported the updated master. | [654ddad](https://github.com/wzz6423/zshell/commit/654ddada63dfd45b810ad0a63cbe765a70cfcd33), [543ce82](https://github.com/wzz6423/zshell/commit/543ce82908721a31747df63c77416919eaa409d9) |
