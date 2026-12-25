"""Verify SessionInfoModel subprocess, PID-graph, and CPU-safety regressions.

Compiles production `SessionInfoModel.swift` and `SessionInfoPanel.swift` with
minimal stubs for unrelated UI dependencies in a temporary directory and runs
deterministic checks without requiring a full Xcode app build.
"""

from pathlib import Path
import platform
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
MODEL_SOURCE = ROOT / "mac/zshell/SessionInfoModel.swift"
PANEL_SOURCE = ROOT / "mac/zshell/SessionInfoPanel.swift"

STUBS = r'''
import AppKit
import Combine
import Darwin
import Foundation

nonisolated struct RemoteHost: Equatable, Sendable {
    let id: String
}

nonisolated enum RemoteHostClient {
    static func processes(
        host: RemoteHost,
        directory: String,
        sessionID: UUID
    ) throws -> [SessionInfoModel.ProcessItem] {
        []
    }
}

final class Project {
    enum PanelRootSource: Equatable {
        case pinned
        case shell
        case foreground(isWorktree: Bool)
    }
    let id = UUID()
    var remoteConnectionState = 0
}

enum Theme {
    static let accent = NSColor.systemBlue
}

enum AppLocalization {
    static let didChange = Notification.Name("AppLocalizationDidChange")
}

enum AppCommand: Hashable {
    case sessionInfoRefresh
    case sessionInfoPortOpen
    case copyURL
    case terminateProcess
    case forceKillProcess
    case copyProcessID
    case copyExecutablePath
    case copyPath
    case revealInFinder
    case openFileInExternalEditor
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    func isCommandEnabled(_ command: AppCommand) -> Bool { true }
    func matches(_ event: NSEvent, command: AppCommand) -> Bool { false }
    func applyCommandShortcut(to item: NSMenuItem, for command: AppCommand) {}
}

final class TerminalManager {
    weak var presentationWindow: NSWindow?
}

final class TerminalSession {
    struct Surface {
        var foregroundPid: pid_t?
        func readVisibleText(maxLines: Int, maxColumns: Int) -> String? { nil }
    }
    let id = UUID()
    var hasExited = false
    var terminalIsAtLiveBottom = true
    var surface = Surface()
    var shellPid: pid_t?
    var title = ""
}

enum ExternalEditor: String {
    case systemDefault
    var title: String { "Editor" }
    var openTitle: String { "Open in Editor" }
    var isAvailable: Bool { false }
    func open(_ url: URL) {}
}

struct VimMode: Equatable {
    let title: String
}

enum VimModeDetection {
    static let transports: Set<String> = []
    static func inspectionPID(
        foregroundPID: pid_t,
        launchPID: pid_t?,
        launchProcessGroup: pid_t?
    ) -> pid_t { foregroundPID }
    static func canInspect(executable: String) -> Bool { false }
    static func detect(
        executable: String,
        title: String,
        text: String,
        previouslyDetected: Bool
    ) -> VimMode? { nil }
}

enum VimCommandCatalog {
    struct Command {
        let keys: String
        let explanation: String
    }
    struct Entry {
        let command: Command
        let modeDescription: String
    }
    static func ordered(for mode: VimMode, query: String) -> [Entry] { [] }
}

func processExecutablePath(pid: pid_t) -> String? { nil }

struct SidebarMotion {
    enum Role { case sidebar }
    func apply(_ view: NSView, as role: Role) {}
    func applyRows(_ views: [NSView], as role: Role) {}
}

final class SidebarListScrollView: NSScrollView {
    var applyMotion: ((SidebarMotion) -> Void)?
}

final class RemoteProjectInfoNSView: NSView {
    func configure(project: Project) {}
}

final class SettingsActionButton: NSButton {
    private var handler: (() -> Void)?
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.handler = action
        self.target = self
        self.action = #selector(invokeHandler)
    }
    @objc private func invokeHandler() { handler?() }
}

final class CenteredIconButtonCell: NSButtonCell {}
'''

DRIVER = r'''
import Darwin
import Foundation

@main
struct SessionInfoModelTests {
    @MainActor
    static func main() {
        var checks = 0
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            print("\(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures += 1 }
        }

        // 1. Subprocess stderr deadlock regression (256 KiB exceeds the 64 KiB pipe buffer).
        let started = Date()
        let output = SessionInfoModel.run(
            "/bin/sh",
            ["-c", "exec /usr/bin/perl -e 'print STDERR \"x\" x 262144; print \"ok\\n\"'"]
        )
        let elapsed = Date().timeIntervalSince(started)
        check(output == "ok\n", "run returns stdout after discarding 256 KiB of stderr")
        check(elapsed < 5.0, "run with 256 KiB stderr finishes under 5s (got \(String(format: "%.3f", elapsed))s)")
        let repeated = SessionInfoModel.run("/bin/sh", ["-c", "printf 'again\\n'"])
        check(repeated == "again\n", "reusing FileHandle.nullDevice keeps subsequent runs working")

        // 2. Cyclic PID graph, zombie bridging, BFS order, and CPU normalization.
        let psOutput = [
            "100 1 S 1.0 100 /bin/zsh",
            "101 100 S nan 200 /usr/bin/self",
            "101 101 S nan 200 /usr/bin/self",
            "102 100 Z 0.0 0 <defunct>",
            "103 102 S inf 300 /usr/bin/after-zombie",
            "104 100 S -inf 400 /usr/bin/cycle-a",
            "105 104 S -5.0 500 /usr/bin/cycle-b",
            "104 105 S -inf 400 /usr/bin/cycle-a",
            "100 105 S 1.0 100 /bin/zsh",
            "106 104 S 12.5 600 /usr/bin/leaf",
        ].joined(separator: "\n")
        let parsed = SessionInfoModel.parseProcesses(from: psOutput, shellPid: 100)
        check(
            parsed.processes.map(\.pid) == [101, 104, 103, 105, 106],
            "parseProcesses terminates on cycles, bridges zombies, visits once, and preserves BFS order"
        )
        check(
            parsed.itemsByPid[102] == nil && parsed.itemsByPid[103] != nil,
            "parseProcesses excludes zombie entries while retaining live descendants"
        )
        check(
            parsed.processes.map(\.cpu) == [0, 0, 0, 0, 12.5],
            "parseProcesses normalizes nan, inf, -inf, and negative CPU values"
        )

        // 3. Non-finite CPU sorting, strict weak ordering, and safe integer formatting.
        typealias Order = SessionInfoPanelView.ProcessOrder
        let items: [SessionInfoModel.ProcessItem] = [
            .init(pid: 50, name: "nan", executable: "/nan", cpu: .nan, memoryKB: 100),
            .init(pid: 30, name: "inf", executable: "/inf", cpu: .infinity, memoryKB: 100),
            .init(pid: 40, name: "neginf", executable: "/neginf", cpu: -.infinity, memoryKB: 100),
            .init(pid: 20, name: "neg", executable: "/neg", cpu: -5.0, memoryKB: 100),
            .init(pid: 60, name: "snan", executable: "/snan", cpu: .signalingNaN, memoryKB: 100),
            .init(pid: 70, name: "zero", executable: "/zero", cpu: 0.0, memoryKB: 100),
            .init(pid: 15, name: "low", executable: "/low", cpu: 2.5, memoryKB: 100),
            .init(pid: 12, name: "tie-b", executable: "/tie-b", cpu: 40.0, memoryKB: 100),
            .init(pid: 11, name: "tie-a", executable: "/tie-a", cpu: 40.0, memoryKB: 100),
        ]
        let sorted = Order.cpu.ordered(items)
        check(
            sorted.map(\.pid) == [11, 12, 15, 20, 30, 40, 50, 60, 70],
            "ProcessOrder.cpu sorts positive values first and tie-breaks normalized values by PID"
        )
        // Verify sorted order is invariant when reversed as input (strict weak ordering check).
        let reversedSorted = Order.cpu.ordered(Array(items.reversed()))
        check(
            reversedSorted.map(\.pid) == sorted.map(\.pid),
            "ProcessOrder.cpu yields deterministic order regardless of input permutation"
        )
        check(
            Order.formattedCPUPercent(.nan) == 0
                && Order.formattedCPUPercent(.signalingNaN) == 0
                && Order.formattedCPUPercent(.infinity) == 0
                && Order.formattedCPUPercent(-.infinity) == 0
                && Order.formattedCPUPercent(-5.0) == 0
                && Order.formattedCPUPercent(2.5) == 2
                && Order.formattedCPUPercent(40.0) == 40
                && Order.formattedCPUPercent(1e30) == Int(Double(Int.max / 2)),
            "formattedCPUPercent clamps oversized values and maps non-finite/negative values to 0"
        )

        // Check normalizedCPU handles -0.0 cleanly as +0.0.
        let zero = SessionInfoModel.normalizedCPU(-0.0)
        check(zero == 0 && zero.sign == .plus, "normalizedCPU turns -0.0 into +0.0")

        print("SessionInfoModel checks: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
'''

with tempfile.TemporaryDirectory(prefix="zshell-session-info-tests-", dir="/tmp") as directory:
    temp = Path(directory)
    stubs = temp / "Stubs.swift"
    driver = temp / "Driver.swift"
    binary = temp / "session-info-tests"
    stubs.write_text(STUBS)
    driver.write_text(DRIVER)
    subprocess.run(
        [
            "xcrun",
            "swiftc",
            "-parse-as-library",
            "-swift-version",
            "5",
            "-default-isolation",
            "MainActor",
            "-target",
            f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path",
            str(temp / "ModuleCache"),
            str(stubs),
            str(MODEL_SOURCE),
            str(PANEL_SOURCE),
            str(driver),
            "-o",
            str(binary),
        ],
        cwd=ROOT,
        check=True,
        timeout=120,
    )
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=15)
