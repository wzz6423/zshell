# Contributing to Zshell

**English** | [简体中文](CONTRIBUTING.zh-CN.md)

You can implement a change and submit a pull request directly. Opening an issue
before starting work is optional.

## Issue

Thank you for opening an issue. Search existing Issues and Discussions first so that reports are not duplicated.

- Use `[Bug] Short problem description` for bug reports, for example `[Bug] Closing the git panel loses focus in the active pane`. Include the zshell version, macOS version and device, installation method, reproduction steps, expected behavior, and actual behavior.
- Use `[Feature] Short request description` for feature requests, for example `[Feature] Remember the file tree scroll position per project`. Describe the problem, the proposed solution, and alternatives you considered.
- Pick one **Area** in the form. It is required and decides the `area:*` label: `Feature Development`, `Bug Fix`, `CI & Build`, `Documentation`, or `Community & Discussion`.
- Say which terminal backend the problem needs, Ghostty or Alacritty, when the report touches the terminal itself. They are separate implementations and a bug rarely reaches both.
- Remove tokens, account details, local paths, and other sensitive information from logs, screenshots, and recordings.
- Report security vulnerabilities privately through [Security Advisories](https://github.com/wzz6423/zshell/security/advisories/new) instead of opening a public issue.
- Automation applies `bug` or `enhancement` together with the matching `area:*` label, and leaves every other label untouched. When the title prefix or a required field does not follow the form, it also applies `needs-more-info` and keeps a single comment listing what is missing; edit the issue and that comment updates itself.
- Issues and pull requests keep a single **Timeline** comment with their submission and completion timestamps in UTC+08:00. Closing an item records its close time; merging a pull request records its merge time. Reopening an item resets completion to `Pending`. On the Project board, `Submitted date` automatically uses the creation date, and `End date` records the close or merge date; reopening clears `End date`. These dates use UTC+08:00. `Start date` and `Target date` remain for scheduling.

## Development setup

```bash
git clone https://github.com/wzz6423/zshell.git
```

A full Xcode installation is required to build the app. Bun is also needed for
`web/` and `mac/scripts/`.

A Rust toolchain ([rustup](https://rustup.rs)) is required: the Alacritty
backend's bridge in `mac/Vendor/alacritty-bridge` is a Rust static library, built
from an Xcode build phase. Building for a second architecture needs its target
installed too — `rustup target add x86_64-apple-darwin`.

`mac/Vendor/STTextView` is a fork of STTextView with local layout, gutter, and
find/replace fixes documented in [ZSHELL_PATCHES.md](mac/Vendor/STTextView/ZSHELL_PATCHES.md).
`mac/zshell.xcodeproj` references it as a *root package* — a
folder in the project's top-level group — rather than through Xcode's **Add
Package Dependency… > Add Local…**. That distinction is load-bearing:
`STTextView-Plugin-Neon` depends on `krzyzanowskim/STTextView`, SwiftPM derives
package identity from the last path component, so the fork and the remote both
claim `sttextview`. Only a root package may override a same-identity dependency.
Registered as a local package reference the fork instead resolves alongside a
`Conflicting identity for sttextview` warning that Apple has said will become an
error. Re-add the fork by dragging the folder into the project; never through
**Add Local…**.

### Local development signing

Debug builds use an Apple Development certificate from your own login keychain.
Create the ignored local configuration from the tracked template, then replace
only its placeholder Team ID:

```bash
cp mac/Config/Local.example.xcconfig mac/Config/Local.xcconfig
```

`mac/Config/Local.xcconfig` is ignored and must never be committed. Keep
`CODE_SIGN_IDENTITY = Apple Development`. Confirm that an Apple Development
identity is available, then set `DEVELOPMENT_TEAM` to the `OU` value in that
certificate's subject:

```bash
security find-identity -v -p codesigning
security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
```

Developer ID certificates, notarization credentials, and Sparkle private keys
are release-only materials. Configure them only as described in
[RELEASING.md](mac/RELEASING.md); do not put them in `Local.xcconfig` or the
repository.

### Build and verify

Open `mac/zshell.xcodeproj` and run the `zshell` scheme, or:

```bash
xcodebuild -project mac/zshell.xcodeproj -scheme zshell -configuration Debug -destination 'platform=macOS,arch=arm64' build
```

Add `DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer` if you only have Xcode beta.

`make run` builds and launches the Debug app in one step, and `make update`
restarts a running one. Both show a short build status and Xcode warnings and
errors by default. Use `make run VERBOSE=1` or `make update VERBOSE=1` for the full
build output. The Rust build phases synchronize changed input contents
into their sandboxed build directories so Cargo can reuse unchanged dependencies.

Run `make run ZSHELL_DEBUG_UPDATE_PREVIEW=1` to exercise the update interface
in Debug. In **Settings → Feedback & Updates**, check for the preview release,
start or cancel the simulated download, and exercise the restart action. The
idle check action and ready-to-restart action show a continuous blue perimeter
glow. With Reduce Motion enabled, the glow stays static. The preview only changes
in-memory state.

Run `make run ZSHELL_DEBUG_UPDATE_NOTICE=1` to preview **Update Installed**
above the project sidebar toolbar. Open the sidebar if it is hidden. The notice
appears once per launch and disappears after six seconds. Click it to open
**Feedback & Updates**. This preview leaves the saved build number unchanged.

Verify the resulting bundle with:

```bash
make run
codesign --verify --deep --strict --verbose=2 'mac/build/debug/Build/Products/Debug/zshell Debug.app'
```

`make build-package` produces locally signed arm64, x86_64, and Universal DMG/ZIP
packages and signed feeds without publishing. Configure the stable release identity
and Sparkle key as described in [RELEASING.md](mac/RELEASING.md). `make clean` stops the Debug app and
removes build and website artifacts. All of these write to `mac/build/` or other
ignored output directories; remove them before committing.

A Debug build is `sh.zshell.dev` and keeps its own state, so it can run beside an
installed Zshell without clobbering it: settings go to
`~/.config/zshell-dev/config.toml`, and the session snapshot, sidebar widths, and
Sparkle preferences live under the separate bundle id.

Run `make format` to format all tracked Swift and Rust sources, including vendored
packages, or `make format-check` to check them without writing files. The commands
use Xcode's `swift-format` with `.swift-format` and stable `rustfmt` with
`rustfmt.toml`, respecting each Cargo package's Rust edition. Python 3.11 or later
is required. Swift formatting keeps declaration order and existing language
constructs. Grammar test inputs retain their original text because their syntax
errors and highlight column markers are part of the fixture.

To verify SSH against an isolated test host without editing personal SSH files,
launch the app with `ZSHELL_SSH_CONFIG_FILE` pointing to a readable absolute
OpenSSH configuration. The terminal and remote Files/Git operations share this
`-F` override; host-key verification remains enabled. Remote server and production
CLI checks are documented in [remote/README.md](remote/README.md).

### Remote browser lifecycle checks

Run `python3 mac/tests/test_browser_remote_routing.py` to verify authenticated
SSH forwarding and the production SOCKS relay with private local servers. Use
`--relay-only` for disconnect/reconnect, partial handshakes, half-close and
connection cleanup checks; add `--source-ref <commit>` to reproduce an earlier
relay implementation. In a separate run, `--derived-data <directory>` exercises
the built AppKit browser with Ghostty and Alacritty; it cannot be combined with
`--source-ref`. The fixture removes its servers,
keys, binaries and module caches.

### PTY session lifecycle checks

Run `python3 mac/tests/test_pty_mux_session_lifecycle.py` for the persistent PTY
process lifecycle regression checks. The fixture uses real shells, job-control
groups, detach/reattach, and concurrent termination while replacing only the
renderer mirror. To verify the original failure, use `--source-ref <commit>
--case exited`, or add `--built-app '/path/to/zshell Debug.app'` to exercise a
compiled Debug module and its real terminal mirror. The fixture removes its
binaries, module cache, and private state.

Run `python3 -B mac/tests/test_terminal_ai_input_surfaces.py --persistent` after
a Debug build to check prompt selection and cursor movement with both backends.
The checks cover new shells, retained shells, reattachment, stale launch files,
and a draft retained across reattachment. Set `ZSHELL_TEST_DERIVED_DATA` to use
an isolated build. The fixture removes its private PTYs and temporary files.

Run `python3 -B mac/tests/test_editor_draft_archive.py` to check draft recovery
and quota eviction when backups share a second but have different subsecond
timestamps. It also covers malformed records and expiry without an app build.
Add `--source-ref <commit>` to reproduce an earlier archive implementation.
The fixture removes its files, binaries, and module cache.

### Memory soak checks

Use the PID-scoped sampler for long-running lifecycle or terminal memory checks:

```bash
python3 mac/scripts/memory-soak.py --pid <zshell-pid> --output /tmp/zshell-soak \
  --warmup 60 --duration 1800 --interval 5 --label alacritty-lifecycle \
  --heap --leaks
```

The sampler only observes the supplied process; it never launches or stops Zshell.
It writes the raw `footprint` JSON, sample CSV, summary JSON, and requested
`heap`/`leaks` snapshots into a new or empty output directory. A `leaks` result
of `findings` is preserved in the summary and output rather than treated as a
sampler failure. Keep the workload and window geometry fixed, allow the warmup
to finish, then repeat a realistic operation throughout sampling—for example,
create a terminal, generate bounded output, split it, close both panes, and pause
briefly. Run the same sequence for both terminal backends; changing the backend
only affects terminals created after the setting changes.

Compare `net_growth_mib` and `linear_slope_mib_per_hour` across repeated runs, not
just `peak_footprint_mib`: Metal drawable pools and caches may grow and later be
reclaimed. A positive slope is a signal to investigate, not proof of a leak. Use
Instruments **Allocations** with **Record reference counts** for still-reachable
objects, and **Leaks** for unreachable allocations; archive the trace alongside
the JSON results. `--max-growth-mib` is available for a scenario-specific failure
threshold once a stable baseline has been measured—it intentionally has no default.

Repository skills live in [`skills/`](skills/). Use
[app development](skills/zshell-app-development/SKILL.md) for implementation and validation,
and [release](skills/zshell-release/SKILL.md) for release preparation or publishing.
The app-bundled `zshell-automation` skill remains in `mac/zshell/Skills/`.

### Workspace performance checks

For comparable app measurements, use Python 3.11+ on the same Mac with two
trusted local Release builds of the same architecture. Keep the display, window
size and focus unchanged. Let other builds finish first.

```sh
python3 -B mac/scripts/benchmark-terminal.py --rounds 3 \
  --app stable /path/to/stable/zshell.app --app candidate /path/to/candidate/zshell.app
```

Each run opens a fresh, locally re-signed copy with a private home, preferences
and PTY directory. Updates, AI integration and persistent sessions are disabled.
The script alternates build order, tests both backends, waits two seconds,
samples ten seconds idle, then prints 8,000 styled rows and completes 12 short
commands using shell integration markers. It checks every completion and the
500-line history before and after quit. The runner checks whether Zshell is
frontmost before idle, before output and after autosave. Runs of the same
backend must agree on focus, grid dimensions and history hash. Each JSON line
describes one run.
Compare medians of `workload.cpu_seconds`, `workload.logical_write_bytes` and
`workload.footprint_mib`. The workload includes at least 750 ms after the last
acknowledgement for autosave and rendering (`drain`). `commands` and `ack_seconds`
cover only the 12 short commands. `lifetime_peak_mib` includes startup.

For a custom workload, sample a single PID with `python3 -B mac/scripts/monitor_performance.py
--pid PID --interval 1 --count 30`. The script only observes that process.
It emits JSON lines for each interval and the full measurement. CPU uses 100%
per core. Shell, helper and daemon costs are separate. Check a real isolated
persistent relay with `python3 -B mac/tests/test_pty_mux_relay.py --built-app
'/path/to/zshell Debug.app' --check-idle`. Omit `--check-idle` to measure an
older build with periodic polling. Keep raw samples outside the checkout.

Run these focused checks with macOS and Xcode before comparing app-wide CPU or
memory samples:

```sh
python3 -B mac/tests/test_git_refresh_lifecycle.py
python3 -B mac/tests/test_git_command_runner.py
python3 -B mac/tests/test_git_status.py
python3 -B mac/tests/test_terminal_text_shaper.py --benchmark
```

The Git checks exercise cancellation during repository switches and mutations,
process cleanup, and directory-decoration lookup against a full-scan reference.
Run `python3 -B mac/tests/test_git_status_snapshot.py` for combining-mark file
paths and branch names, including renames, conflicts, ignored paths, and line totals.
The lifecycle fixture uses real local Git processes and a remote transport test
double. The text-shaper check compares cached glyphs with fresh CoreText output
and reports the median of five cache-hit runs. Add `--source-ref <commit>` to
that check to run the same fixture against an earlier implementation. Each
fixture removes its temporary binaries and inputs.

Compare timings on the same machine with the same workload. These are local
hot-path measurements, not whole-app CPU or memory reductions. Follow them with
a Debug build and the relevant production-surface checks; use the memory soak
procedure above for sustained memory behavior.

## Website and docs

The site is in [`web/`](web/README.md); user documentation is MDX under
`web/content/docs`. It is written for people using the app — anything that only
matters when you are building it belongs here instead. See the
[website guide](web/README.md) for local commands, prerendering, deployment,
and documentation URLs.

## Localization

Zshell’s development language is English. The app and website support the same
17 languages, with app translations maintained in Xcode String Catalogs. See
[LOCALIZATION.md](mac/LOCALIZATION.md) for translating existing text, adding a
language, testing a localization, and writing localizable Swift.

Translation-only pull requests are welcome. Xcode’s catalog editor and XLIFF
export/import workflow both work; contributors do not need to edit Swift.

## Branches and commits

- Create branches from the latest `main` and prefix them with the type the pull request will declare — `feat/` (or `feature/`), `fix/`, `docs/`, `style/`, `refactor/`, `perf/`, `test/`, `chore/`, `build/`, `ci/`, or `revert/` — such as `fix/pane-focus-loss` or `ci/skip-directive-timing`.
- Use the English [Conventional Commits](https://www.conventionalcommits.org/) format, such as `type(scope): description` or `fix(terminal): restore focus after closing the git panel`.
- Keep one branch and one pull request focused on one clear goal; avoid formatting-only changes and unrelated refactors.
- Ordinary contributions target `main` through a pull request. Maintainer-authorized releases commit and push release changes directly on the latest `main`, including Zshell's website and cask copy and the Homebrew tap; no release branch or PR is required. Development and skill edits still use PRs.

## Pull Request

Thank you for opening a pull request. Check these requirements while it is awaiting review.

- The **PR title** must use an English Conventional Commit subject, for example:
  - `feat(terminal): add per-pane scrollback search`
  - `fix(git): resolve stale diff after a branch switch`
  - `docs: update contributing guidelines`
  Allowed types are `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `chore`, `build`, `ci`, and `revert`.

- The **PR body** must be in English and contain the `Summary`, `GitHub Project`, `PR Type`, `Validation`, `Risk and Rollback`, `Related Issue`, and `AI Attribution` sections that `.github/PULL_REQUEST_TEMPLATE.md` provides.
  - `GitHub Project` keeps the template value `- Project: zshell Development`. `Project Automation` reads it to place the pull request on the shared board.
  - In `GitHub Project`, add required `Start date` and `Target date` values in `YYYY-MM-DD` format, each exactly once. Missing, blank, duplicate, or invalid dates fail `PR Quality`. `Submitted date` automatically uses the creation date in UTC+08:00; `End date` is filled automatically when the pull request is closed or merged and cleared when it reopens. Neither needs to be entered manually.
  - `PR Type` declares exactly one `- Type:` value, and it must match the type in the title. `PR Updates` turns it into a label, for example `fix` into `bug`.
  - Every `Validation` block must declare `passed`, `failed`, or `not run`. `passed` and `failed` need `Command` and `Result`; `not run` needs `Reason`.
  - `Related Issue` must either close an issue with a keyword such as `Closes #123`, which also applies the `development` label, or be exactly `None`.
  - `AI Attribution` must declare `- Agent:`. Any agent other than `None` requires a matching `- Co-authored-by: Name <email>` line, which must also appear as a trailer on at least one commit, and applies the `ai-assisted` label.

  Example PR title: `ci: add a repository hygiene check`

  Example PR body:

  ```markdown
  ## Summary
  - Add a repository hygiene check.

  ## GitHub Project
  - Project: zshell Development
  - Start date: 2026-10-05
  - Target date: 2026-10-12

  ## PR Type
  - Type: ci

  ## Validation
  - Status: passed
  - Command: bash .github/scripts/check-repository-hygiene.sh
  - Result: Repository hygiene check passed.

  ## Risk and Rollback
  - Risk: Only repository automation is affected.
  - Rollback: Revert this pull request.

  ## Related Issue
  Closes #123

  ## AI Attribution
  - Agent: Claude Code
  - Co-authored-by: Claude <noreply@anthropic.com>
  ```

- `PR Quality` validates this format. The read-only `PR Automation` check verifies AI co-authorship. Both checks must pass before merging. `PR Updates` runs on the default branch to apply labels, assign the pull request and synchronize the project.
- There is no unit test target: app changes are proven by building and running Zshell and exercising the change, so describe what you did and the results in `Validation`. Run `cargo test --locked` in `mac/Vendor/alacritty-bridge` for bridge changes, `bun run typecheck && bun run build` in `web/` for site changes, and `bunx tsc --noEmit` in `mac/` for anything under `mac/scripts/`. Install dependencies with `bun install --frozen-lockfile` in each package before running Bun checks.
- Build all new UI in AppKit. SwiftUI is legacy and must not be introduced or expanded; materially changing an existing SwiftUI view means migrating the affected UI to AppKit.
- Update the relevant documentation when changing user-visible behavior, build instructions, or the release process. [CHANGELOG.md](CHANGELOG.md) is written for end users, so it records the shipped outcome rather than the fixes and refactors on the way there, and the version is bumped only by a release, never by a pull request.
- Do not commit `mac/build/`, `mac/Vendor/alacritty-bridge/target`, `node_modules`, `dist`, downloaded files, logs, tokens, signing materials, or personal data. `Repository Hygiene` fails on them.
- Protected branches use reviewed pull requests with passing checks for ordinary contributions. Maintainer-authorized releases are the sole direct-push exception on `main`, using the maintainer's existing permissions as described in [RELEASING.md](mac/RELEASING.md).

## Automated pull request reviews

CodeRabbit reviews pull requests, including drafts and pull requests targeting another
feature branch. Keep `@coderabbitai summary` in the template's `Summary` section for
its generated English summary. Its repository settings live in `.coderabbit.yaml`.

A maintainer must install the CodeRabbit GitHub App for this repository. Public
repository reviews use CodeRabbit's free open-source offering. Reviews start
alongside CI and continue on subsequent pushes. Keep the project dates, validation
reports, risk assessment, and attribution filled in as usual. Handle findings through
the normal review process and record build and behavior checks in `Validation`.

## Skipping CI

Maintainers and requested reviewers can skip checks that a change cannot affect, for example a documentation-only fix. Write the directive on its own line in a pull request comment:

| Directive | Effect |
| --- | --- |
| `skip-all` | Skips every workflow listed in `.github/ci-skip.json`. |
| `skip-<workflow>` | Skips one workflow by name, file name or alias, such as `skip-mac`, `skip-web-ci` or `skip-Web CI`. |
| `unskip-all` | Clears every skip directive. |
| `unskip-<workflow>` | Restores one workflow. |

- Free text may follow the directive, for example `skip-all: documentation only change`.
- A workflow may be named the way GitHub displays it, spaces included, so `skip-Repository Hygiene` and `skip-hygiene` are the same directive. The longest name that matches wins and the words left over become the note.
- Directives are honored only from the repository owner, an organization member, a collaborator, or a requested reviewer. Bot comments are ignored.
- `CI Skip` cancels the runs in flight, reports the skipped checks as successful so the required checks stay satisfied, applies the `skip-ci` label, and edits one summary comment with the current decision.
- The whole comment thread is replayed on every comment, so the newest directive always wins.
- A directive expires as soon as a newer commit is pushed: it can only speak about the code its author had seen, and a check reported as successful would otherwise let the new commit merge unbuilt. `CI Skip` re-runs on every push to drop the `skip-ci` label and restore the checks, and the summary comment lists the directives that expired. Comment the directive again to skip the new commit as well.
- A maintainer can re-apply the current decision without a new comment from **Actions -> CI Skip -> Run workflow**, passing the pull request number.
- `.github/ci-skip.json` maps each workflow to the check names it publishes. `Test CI Scripts` fails when the manifest drifts from the workflow files.

## Path-scoped checks

A platform workflow only runs when the pull request touches the files it builds, so a documentation change never boots a macOS runner:

| Workflow | Runs when the pull request touches |
| --- | --- |
| `macOS App` | `mac/zshell/**`, `mac/zshell.xcodeproj/**`, `mac/Vendor/**`, `mac/Config/**`, `mac/Makefile`, `Makefile`, `mac/scripts/build-alacritty-bridge.sh`, `mac/scripts/build-remote-server.sh`, `remote/**`, `.github/**` |
| `Remote Sessions` | `remote/**`, `mac/Vendor/alacritty-bridge/**`, `.github/**` |
| `Release Scripts` | `mac/scripts/**`, `mac/package.json`, `mac/bun.lock`, `mac/tsconfig.json`, `.github/**` |
| `Web CI` website build | `web/**`, `.github/**` |
| `Skill CI` | `skills/**`, `mac/zshell/Skills/**`, `.github/**` |

- The `paths` field of `.github/ci-skip.json` owns the scopes, and a workflow that declares none always runs. `CI Lint`, `Repository Hygiene`, `PR Quality Gates`, `CodeQL` and `Dependency Review` therefore run on every pull request.
- `CodeQL (JavaScript)` also runs on every pull request: its database includes macOS scripts and vendored JavaScript outside `web/`. The `Web CI` path filter applies only to the website build.
- `mac/scripts/build-alacritty-bridge.sh` is deliberately owned by two workflows: it lives under `mac/scripts/`, but it is also the Xcode build phase that produces the Alacritty backend's static library.
- `mac/scripts/build-remote-server.sh` and `remote/**` also trigger the app build because the macOS bundle includes the host executable.
- Any change under `.github/` runs everything, because a change to CI must be proven against every platform.
- The jobs are skipped by a job condition instead of a workflow `paths:` filter, so a required check reports success rather than staying pending forever.
- A renamed file is matched under both its old and its new path, and the comparison ignores case.
