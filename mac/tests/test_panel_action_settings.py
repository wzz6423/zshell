"""Check that panel command settings guard native action entry points.

Run: python3 -B mac/tests/test_panel_action_settings.py
This source-level harness does not build or launch the app. It checks the
production gates and menu routes that the app build must type-check.
"""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
CHECKS = []


def source(path):
    return (ROOT / path).read_text()


def require(text, fragment, context):
    if fragment not in text:
        raise AssertionError(f"{context}: missing {fragment}")
    CHECKS.append(context)


def main():
    files = source("mac/zshell/AppKitFileTreePanel.swift")
    git = source("mac/zshell/AppKitGitPanelView.swift")
    sections = source("mac/zshell/AppKitWorktreeSectionView.swift")
    info = source("mac/zshell/SessionInfoPanel.swift")
    recent = source("mac/zshell/RecentCommitsView.swift")
    browser = source("mac/zshell/BrowserView.swift")
    manager = source("mac/zshell/TerminalManager.swift")
    profile = source("mac/zshell/BrowserProfileImportController.swift")
    project = source("mac/zshell/Project.swift")

    for panel, name in ((files, "AppKitFileTreePanel"), (git, "GitPanelNSView"), (info, "SessionInfoPanelView")):
        require(panel, "static let commands: [AppCommand]", name)
        require(panel, "static func canPerformCommand(_ command: AppCommand, for manager: TerminalManager)", name)
        require(panel, "static func performCommand(_ command: AppCommand, for manager: TerminalManager)", name)

    require(manager, "GitPanelNSView.canPerformCommand(command, for: self)", "global Git validation")
    require(manager, "AppKitFileTreePanel.canPerformCommand(command, for: self)", "global Files validation")
    require(manager, "SessionInfoPanelView.canPerformCommand(command, for: self)", "global Info validation")
    require(files, "applyCommandShortcut(to: self, for: command)", "Files context menu binding")
    require(git, "applyCommandShortcut(to: self, for: command)", "Git context menu binding")
    require(info, "applyCommandShortcut(to: self, for: command)", "Info context menu binding")
    require(files, "manager?.previewFile(item.path)", "file row preview route")
    require(manager, "guard AppSettings.shared.isCommandEnabled(.openFile) else { return }\n        selectedProject?.openFile(path, behavior: .preview)", "preview disable gate")
    require(git, "if command == .gitSync, !canSync { return }", "composite Git sync gate")
    require(git, "model.hasUpstream || AppSettings.shared.isCommandEnabled(.gitPull)", "Git sync pull constituent")
    require(git, "&& AppSettings.shared.isCommandEnabled(.gitPush)", "Git sync push constituent")
    require(git, "!model.isBusy, AppSettings.shared.isCommandEnabled(command)", "Git busy and enabled gate")
    require(info, "guard source == nil, self.rowActions[target] != nil else { return }", "local process signal gate")
    require(recent, "func canPerformCommand(_ command: AppCommand)", "recent commit target validation")
    require(recent, ".gitCopyCommitHash", "recent commit hash action")
    require(recent, ".gitCopyCommitMessage", "recent commit message action")
    require(browser, "self.cancelLoading()", "browser safety cancellation")
    require(browser, "func stopLoading() {\n        guard AppSettings.shared.isCommandEnabled(.stopBrowserLoading)", "user Stop gate")
    require(profile, "guard AppSettings.shared.isCommandEnabled(.importBrowserData)", "browser import gate")
    require(sections, "AppSettings.shared.isCommandEnabled(.gitRemoveWorktree)", "worktree menu gate")
    require(project, "func openFileToSide(_ path: String) {\n        guard AppSettings.shared.isCommandEnabled(.openFileToSide)", "Project side-open gate")
    print(f"Panel action settings: {len(CHECKS)} source boundary checks passed")


if __name__ == "__main__":
    main()
