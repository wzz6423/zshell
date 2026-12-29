"""Exercise Git status worker ownership and cancellation without an app build.

Run: python3 -B mac/tests/test_git_refresh_lifecycle.py
The complete production model and Git runner execute against disposable Git
repositories. Only remote transport and terminal worktree removal are stubbed.
All helpers, binaries, module caches, and preferences are temporary.
"""

import os
from pathlib import Path
import platform
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[2]


def main():
    with tempfile.TemporaryDirectory(prefix="zshell-git-refresh-", dir="/tmp") as directory:
        temporary = Path(directory).resolve()
        model = (ROOT / "mac/zshell/GitStatusModel.swift").read_text()
        review = (ROOT / "mac/zshell/DiffReview.swift").read_text()
        agent = (ROOT / "mac/zshell/AgentTurnReview.swift").read_text()
        content_view = (ROOT / "mac/zshell/ContentView.swift").read_text()
        sync_start = content_view.index("    private func syncGit() {")
        sync_git = content_view[sync_start:content_view.index("\n    }", sync_start) + len("\n    }")].replace(
            "    private func syncGit() {", "    func syncGit() {", 1
        )
        source = temporary / "GitStatusModel.swift"
        # Test-only accessors retain the production methods and private storage.
        source.write_text(model + """
extension GitStatusModel {
    var testStatusTask: Task<StatusLoadResult, Never>? { statusTask }
    var testStatusWatchdog: Task<Void, Never>? { statusWatchdog }
}
""")
        support = temporary / "Support.swift"
        support.write_text("import Foundation\nimport Combine\nimport CryptoKit\nimport Darwin\n"
                           + review[review.index("enum DiffReviewLayer:"):
                                    review.index("@MainActor\nfinal class DiffReviewButton:")]
                           + agent[agent.index("nonisolated enum AgentReviewError:"):
                                   agent.index("struct AgentReviewTurn:")]
                           + """
@MainActor enum TerminalManager {
    static func removeWorktreeFromGitPanel(_ value: SessionWorktree) async throws {
        fatalError("Worktree removal is outside this fixture")
    }
}

enum AppCommand {
    case gitCreateBranchFromCommit
    case gitCherryPickCommit
    case gitRevertCommit
}

@MainActor final class AppSettings {
    static let shared = AppSettings()
    func isCommandEnabled(_ command: AppCommand) -> Bool { true }
}

@MainActor struct FixtureSession {
    var currentDirectoryPath = ""
    var foregroundDirectoryPath: String?
}

@MainActor struct FixtureProject {
    var isRemote: Bool
    var fileSource: FileSource
    var remoteEndpoint: SSHEndpoint?
    var remoteDirectory: String?
    var selectedSession: FixtureSession?

    func panelRoot(followingSessionAt: String, foregroundAt: String?) -> (root: String, source: Int) {
        (followingSessionAt, 0)
    }
}

@MainActor final class FixtureManager {
    var selectedProject: FixtureProject?
}

@MainActor final class SyncGitHarness {
    let manager = FixtureManager()
    let git: GitStatusModel
    init(git: GitStatusModel) { self.git = git }
""" + sync_git + "\n}\n")
        binary = temporary / "git-refresh-tests"
        subprocess.run([
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-default-isolation", "MainActor",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-warnings-as-errors", "-O",
            "-target", f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path", str(temporary / "ModuleCache"),
            str(ROOT / "mac/zshell/GitProxy.swift"),
            str(ROOT / "mac/zshell/GitCommandRunner.swift"),
            str(ROOT / "mac/zshell/SessionWorktreeService.swift"),
            str(source), str(support), str(ROOT / "mac/tests/GitRefreshLifecycleTests.swift"),
            "-o", str(binary),
        ], cwd=ROOT, check=True, timeout=120)
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        preferences = temporary / "preferences"
        preferences.mkdir()
        environment.update(CFFIXED_USER_HOME=str(preferences),
                           GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
        completed = False
        try:
            subprocess.run([str(binary), str(temporary)], cwd=ROOT,
                           env=environment, check=True, timeout=30)
            completed = True
        finally:
            if not completed:
                # Helpers are finite even if an assertion stops the probe.
                time.sleep(3)


if __name__ == "__main__":
    main()
