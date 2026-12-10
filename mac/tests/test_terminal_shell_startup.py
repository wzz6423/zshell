"""Run production GUI startup cleanup and launch scripts in disposable zsh PTYs."""

import errno
import json
import os
from pathlib import Path
import pty
import select
import shlex
import shutil
import signal
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "mac/zshell"


class TerminalShellStartupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="zshell-startup-build-", dir="/tmp")
        cls.addClassCleanup(cls.build.cleanup)
        directory = Path(cls.build.name)
        session = (SOURCE / "TerminalSession.swift").read_text()
        methods = session[session.index("    private static func makeLaunchScript("):
                          session.index("    /// The configured argv is read once")]
        entry = (SOURCE / "main.swift").read_text()
        cleanup = entry[entry.index('if getenv("ZSHELL_TERMINAL_ID") != nil {'):
                        entry.index("\nzshellApp.main()")]
        connections = (SOURCE / "PersistentCLIConnection.swift").read_text()
        private_io = connections[connections.index("    static func preparePrivateDirectory"):connections.rindex("}")]
        wire = (SOURCE / "PTYMux.swift").read_text()
        write_all = wire[wire.index("    static func writeAll"):wire.index("    private static func readExactly")]
        helper = directory / "main.swift"
        helper.write_text(r'''
import Darwin
import Foundation
enum CLIError: Error { case message(String) }
enum PTYMuxConstants { static let maximumFrameBytes = 256 * 1024 }
enum PTYMuxWire { static func errnoError(_ operation: String) -> CLIError { .message(operation) }
''' + write_all + r'''
}
enum PersistentCLIConnection {
''' + private_io + r'''
}
enum TerminalBackend: String {
    case libghostty, alacritty
    var environmentName: String { rawValue }
    var termProgram: (name: String, version: String) { ("ghostty", "test") }
}
struct AgentConversationIdentity {
    struct ResumeLaunch {
        var configurationVariables: Set<String>
        var environment: [String: String]
        var workingDirectory: String
    }
}
struct AppSettings {
    static var shared = AppSettings()
    var shellCompletions = false
    var notifyFinishSeconds = 0
    var notifyOnError = false
}
struct Session {
    static func loginShell() -> String { "/bin/zsh" }
''' + methods.replace("private static func", "static func") + r'''
}
''' + cleanup + r'''
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let backend = TerminalBackend(rawValue: CommandLine.arguments[2])!
let direct: [String]? = CommandLine.arguments[3] == "direct" ? ["/bin/zsh", "-l"] : nil
let integration = try Session.makeShellIntegrationArtifacts(in: directory, shellPath: "/bin/zsh")
let script = Session.makeLaunchScript(
    backend: backend, shellPath: "/bin/zsh", commandArguments: direct,
    initializationCommand: nil, pidFileURL: nil, replayFileURL: nil,
    shellIntegrationDirectoryURL: direct == nil ? integration : nil)
let environment = ProcessInfo.processInfo.environment
let data = try JSONSerialization.data(withJSONObject: ["script": script, "environment": environment])
FileHandle.standardOutput.write(data)
''')
        cls.helper = directory / "startup-probe"
        shutil.copytree(SOURCE / "ShellIntegration", directory / "ShellIntegration")
        subprocess.run([
            "xcrun", "swiftc", str(helper),
            str(SOURCE / "TerminalCommandTaskShellIntegration.swift"),
            str(SOURCE / "TerminalCommandNotificationResult.swift"),
            str(SOURCE / "TerminalNextCommandNotification.swift"),
            str(SOURCE / "TerminalBashShellIntegration.swift"),
            str(SOURCE / "TerminalShellCompletions.swift"),
            "-module-cache-path", str(directory / "modules"), "-o", str(cls.helper),
        ], check=True)

    def check_startup(self, mode, backend="alacritty", direct=False):
        with tempfile.TemporaryDirectory(prefix="zshell-startup-", dir="/tmp") as temporary:
            root = Path(temporary)
            home = root / "home"
            home.mkdir()
            user = home
            if mode == "custom":
                user = root / "custom-dotfiles"
                user.mkdir()
            launch = root / "launch"
            launch.mkdir()
            log = root / "startup.log"
            quoted_log = shlex.quote(str(log))
            (user / ".zshrc").write_text(
                f"print -r -- user-zshrc >> {quoted_log}\n"
                "export USER_ZSH_CONFIG=loaded\nPROMPT='USER-CONFIG-READY> '\nRPROMPT=''\n")
            (user / ".zlogin").write_text(f"print -r -- user-zlogin >> {quoted_log}\n")
            environment = {
                "HOME": str(home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/zsh",
                "TERM": "xterm-256color", "LC_ALL": "en_US.UTF-8",
            }
            if mode != "clean":
                environment.update({
                    "ZSHELL_TERMINAL_ID": "parent-pane",
                    "ZSHELL_PTY_MUX_DIRECTORY": str(root / "parent-mux"),
                    "ZSHELL_PERSISTENT_CONNECTION": "parent-connection",
                    "ZSHELL_PERSISTENT_TOKEN": "parent-token",
                })
            if mode == "stale":
                environment.update({
                    "ZDOTDIR": str(root / "deleted-parent" / "zsh-integration"),
                    "ZSHELL_ORIGINAL_ZDOTDIR": str(user),
                    "ZSHELL_INIT_COMMAND": "false",
                })
            elif mode == "custom":
                environment.update(ZDOTDIR=str(user), ZSHELL_ORIGINAL_ZDOTDIR=str(home))
            payload = json.loads(subprocess.check_output([
                str(self.helper), str(launch), backend, "direct" if direct else "default",
            ], env=environment, text=True))
            pid, descriptor = pty.fork()
            if pid == 0:
                os.execve("/bin/sh", ["/bin/sh", "-c", payload["script"]], payload["environment"])
            try:
                output = b""
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if select.select([descriptor], [], [], 0.05)[0]:
                        try:
                            output += os.read(descriptor, 65536)
                        except OSError as error:
                            if error.errno != errno.EIO:
                                raise
                            break
                        if b"USER-CONFIG-READY> " in output:
                            break
                self.assertIn(b"USER-CONFIG-READY> ", output,
                              f"{mode}: user's configured zsh startup files did not load")
                self.assertEqual(log.read_text().splitlines(), ["user-zshrc", "user-zlogin"])
            finally:
                os.close(descriptor)
                try:
                    os.kill(pid, signal.SIGHUP)
                except ProcessLookupError:
                    pass
                os.waitpid(pid, 0)

    def test_clean_gui_loads_user_zsh(self):
        self.check_startup("clean")

    def test_gui_from_parent_pane_loads_user_zsh(self):
        for backend in ("alacritty", "libghostty"):
            for direct in (False, True):
                with self.subTest(backend=backend, direct=direct):
                    self.check_startup("stale", backend, direct)

    def test_gui_preserves_user_custom_dotfiles_directory(self):
        self.check_startup("custom")


if __name__ == "__main__":
    unittest.main()
