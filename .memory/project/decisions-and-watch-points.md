# Decisions and watch points

## Source and license boundaries

The [Kero notice](../../mac/zshell/ThirdPartyNotices/Kero.txt) identifies specific adapted behavior, source revisions and their MIT terms. It is not a blanket license for the repository or its dependencies. Preserve the notice for those adaptations.

The [root license](../../LICENSE.md) is PolyForm Noncommercial. [STTextView](../../mac/Vendor/STTextView/LICENSE.md) describes separate GPLv3 and commercial terms. The source tree alone cannot establish which additional permissions a distributor holds. Confirm the applicable terms with the maintainer before making a distribution claim.

## An app launch can change agent integrations

`ai.enabled` defaults to true when absent on launch. [App startup](../../mac/zshell/zshellApp.swift) invokes `reconcileAIEnabled()` in [AppSettings](../../mac/zshell/AppSettings.swift). When enabled, this can refresh the [bundled skill](../../mac/zshell/ZshellAutomationSkill.swift), [integration links](../../mac/zshell/ZshellAgentIntegrations.swift) and [lifecycle hooks](../../mac/zshell/ZshellAgentLifecycleHooks.swift) outside Zshell's own configuration. Provider integration installation skips missing roots and refuses unmanaged destinations.

The switch is not a harmless visual test: turning it off removes managed installations. The setting is persisted only after the requested operations succeed, so a partial failure can leave files out of sync with the preference. A managed link to a disposable Debug bundle can also outlive the build. Use isolated homes and configuration roots for these checks. Inspect the actual destinations before cleanup; do not toggle the real preference or delete shared build output to reset a fixture.

## Git hosting and repository automation

- [GitHub is the development source](../../README.md). Gitee mirrors branches for cloning; release assets and feeds follow the distinct dual-host contract in the [release guide](../../mac/RELEASING.md).
- API operations and Git transport are distinct paths; verify the remote branch tip before retrying after a network error. Keep machine-specific credentials and transport workarounds outside repository files.
- Before merging, read the active branch rules and PR status; confirm required checks and approval, resolve threads and update the branch if needed. A squash or rebase satisfies a linear-history requirement but does not replace review.
- CI and development targets follow the Zisla conventions but are implemented in this repository. The [PR template](../../.github/PULL_REQUEST_TEMPLATE.md), [label contract](../../.github/pr-automation.json), [metadata validator](../../.github/scripts/pr-metadata.rb) and [checks manifest](../../.github/ci-skip.json) have to agree. Historical setup assumptions are not a substitute for checking the current workflows.
