# Development and verification

## Build the bundle you intend to test

[Root Makefile](../../Makefile) forwards app targets to the [macOS Makefile](../../mac/Makefile). `make run` builds and opens the Debug bundle at a stable DerivedData path. It clears inherited in-app CLI state so a launch from a Zshell pane opens the GUI rather than invoking the CLI. `make update` first stops Debug; it does not run the software updater.

Debug and Release have separate identities (`sh.zshell.dev` and `sh.zshell`) and preferences. Debug update preview exercises UI, not a signed upgrade. Agent integrations can still affect external files: see [launch side effects](decisions-and-watch-points.md#an-app-launch-can-change-agent-integrations).

## Choose a check that can catch the failure

| Change | Evidence to collect |
| --- | --- |
| Native UI | Build and exercise the affected path in the Debug app. A source-sliced fixture alone cannot check hit testing, focus, scrolling or the active window. |
| Terminal behavior | Open a new pane after switching backend. Test Ghostty and Alacritty separately. Include reattachment if state crosses a PTY lifetime. |
| Git, files or settings | Use a disposable repository and isolated configuration. Include failure and cancellation cases, not only the successful path. |
| Remote sessions or browser routing | Use the [remote checks](../../remote/README.md) and [isolated browser fixture](../../mac/tests/test_browser_remote_routing.py). Distinguish a relay-only check from a built-app check. |
| Rust, release scripts or website | Follow the [verification matrix](../../skills/zshell-app-development/references/verify.md) for the package that changed. The app builds Rust targets even though it has no general Xcode unit-test target. |
| Performance | Reuse a fixed workload and window geometry. Compare repeated runs after warmup, not a single peak; see [performance lessons](performance-and-regressions.md). |

### Window and shell checks

- If an Accessibility query reports an invalid window index, confirm that Debug is active and locate the actual window in the same operation. Settings titles can follow the selected category. Capture only the target window by its ID; a screen rectangle may include unrelated applications.
- For prompt selection, history and ZLE, use an interactive pane or a PTY with a disposable history file. A shell running a command string does not exercise interactive line editing.
- Cleanup should remove only this run's temporary files, binaries and build products. `make clean` also stops Debug and deletes shared outputs, so avoid it while another task owns those resources.

## Before submitting

[CONTRIBUTING.md](../../CONTRIBUTING.md) and the [PR template](../../.github/PULL_REQUEST_TEMPLATE.md) define the current contract. Run `make format` before each commit, inspect the diff and stage only the intended files. `make format-check` is read-only. Keep versions and intermediate implementation notes out of ordinary PR release metadata. When changing CI, verify that the workflow and job names still match the manifest with `ruby .github/scripts/ci-skip-directives.rb verify-manifest`.

For every coding task, read the [memory index](../README.md) and relevant entries, then update the appropriate memory document before completion. Keep notes verifiable and concise; update the index when adding a file, and exclude private transcripts and machine-specific details. The [app development skill](../../skills/zshell-app-development/SKILL.md) makes this a required part of the workflow.
