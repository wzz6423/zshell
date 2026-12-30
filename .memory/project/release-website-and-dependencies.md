# Releases, website and dependencies

## Which host serves what?

| Surface | Current contract | Where to check |
| --- | --- | --- |
| Stable releases | GitHub and Gitee each receive arm64, x86_64 and Universal packages with three signed architecture feeds per host. A feed points to its own host's versioned ZIP. | [Release guide](../../mac/RELEASING.md), [publisher](../../mac/scripts/publish-release.ts) |
| Sparkle | Gitee uses `update-release`; GitHub uses `releases/latest`. The app prefers Gitee for mainland China and GitHub elsewhere. It falls back to the system region when country lookup fails, defaults to Gitee if both are unknown, and can retry the other host once. | [App metadata](../../mac/zshell/Info.plist), [runtime selection](../../mac/zshell/Updater.swift) |
| Website downloads | Prerendering reads the Gitee feed with GitHub fallback. The site links to DMGs, while the cask uses native-architecture ZIPs. The older single-host release design is historical, not the current upload layout. | [Website release data](../../web/src/lib/release.ts), [cask generator](../../mac/scripts/bump-cask.ts) |
| Local packaging | `make build-package` prepares signed packages and feeds for all three architectures without publishing. It is not a release or an unsigned Debug build. | [macOS Makefile](../../mac/Makefile), [release workflow](../../skills/zshell-release/SKILL.md) |

The [website changelog](../../web/src/routes/changelog.tsx) shows merged, unreleased changes separately from published versions. Keep upcoming features under `[Unreleased]` in the [product changelog](../../CHANGELOG.md); they must not affect the latest release, download links, or Sparkle notes for a tagged version.

The [Gitee mirror](https://gitee.com/wzz6423/zshell/releases/tag/v0.1.24) removes installer packages and checksums before v0.1.24 because of repository size limits. Older packages remain on [GitHub Releases](https://github.com/wzz6423/zshell/releases). Editing a historical Gitee release note can change the REST `releases/latest` result without changing the permanent Sparkle feed; verify both after editing notices.

## Stable release 0.1.24

Release 0.1.24 uses Sparkle build 27 with the existing signing certificate and update key. The [release notes](../../CHANGELOG.md#0124) cover cross-project agent replies, annotated drafts, turn review, hunk and stash actions, filtered search, browser previews and inspection, broadcast input, pane focus, and background terminal sleep. Gitee rejects the Universal package when bundled artwork exceeds its attachment limit; the 391 locale illustrations keep their aspect ratio and shrink to a 384-pixel long side because the AppKit card renders them within 142 by 96 points.

The package source is [cbe982a](https://github.com/wzz6423/zshell/commit/cbe982a67e4e06bda854bb112a480620c888e599). Later website and cask commits leave that source record intact. All 17 [homepage translations](../../web/src/lib/home-copy/) describe Git history and hunks, browser inspection and local previews, agent turn recovery, cross-project agent replies, and pane focus with broadcast input. The [installation guides](../../web/content/docs/installation.mdx) and [release fallback](../../web/src/lib/release.ts) point to 0.1.24, and Gitee retains installer packages from v0.1.24.

## Stable release 0.1.23

Release 0.1.23 uses Sparkle build 26 and preserves the existing code-signing identity and update key. Its [release notes](../../CHANGELOG.md#0123) include process sorting, source selections in agent context drafts, terminal close confirmation, the sidebar update notice, and release-note and Git-history rendering fixes. The release follows the same three-architecture, dual-host contract above.

The package source is [f6895bb](https://github.com/wzz6423/zshell/commit/f6895bb458b7c195ec0a3b7ea943eecaa16084ef). Later website and cask commits leave that source record intact. All 17 [homepage translations](../../web/src/lib/home-copy/) describe process sorting, source selections, close confirmation and the sidebar update notice. The [installation guides](../../web/content/docs/installation.mdx) and [release fallback](../../web/src/lib/release.ts) point to 0.1.23 while the Gitee retention boundary remains 0.1.22.

## Why a successful Pages build can still render a blank page

[The site](https://wzz6423.github.io/zshell/) lives under `/zshell/`. [Vite](../../web/vite.config.ts) sets the base, the [router](../../web/src/router.tsx) reads `BASE_URL`, and [withBase](../../web/src/lib/utils.ts) prefixes literal public assets and manually fetched endpoints. A root-relative URL can work in development but request a nonexistent resource at the domain root in production.

Publish `web/dist/client` as-is: the prefix belongs inside generated URLs, not in another directory wrapped around the artifact. `dist/server` is only for prerendering. The repository's deployment contract uses the Pages project path. A custom domain needs coordinated DNS and Pages configuration; do not add only a `CNAME` or switch to root-absolute links. Verify both the rendered site and its linked assets, not only the deployment status. See the [site guide](../../web/README.md) and [deployment workflow](../../.github/workflows/web-pages.yml).

## Which dependencies are built?

- The [vendor inventory](../../mac/Vendor/DEPENDENCIES.md) records revisions and patches. These are [vendored copies, not submodules](https://github.com/wzz6423/zshell/commit/2353425f8379de44fc8bf9376e9ed2135d0e9bbc). The [Markdown packages](https://github.com/wzz6423/zshell/commit/75e9480ced2784e241be84245cccb858bcf3910b) also resolve locally.
- Preserve the [STTextView patches](../../mac/Vendor/STTextView/ZSHELL_PATCHES.md) and its Xcode root-package registration. Adding another local dependency with the same SwiftPM identity as the plugin's dependency can cause a conflict. See [development setup](../../CONTRIBUTING.md#development-setup).
- [Dependabot](../../.github/dependabot.yml) schedules Actions, web Bun and Alacritty Cargo updates. Its scope is not an inventory of shipped dependencies. The [Alacritty bridge](../../mac/scripts/build-alacritty-bridge.sh) and [remote server](../../mac/scripts/build-remote-server.sh) are real Rust build inputs. Check how a nested manifest is used before treating a change as either required or irrelevant.
