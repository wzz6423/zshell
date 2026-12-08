"""Check real zsh output boundaries before prompt decoration.

Run: python3 -B mac/tests/test_zsh_command_output_boundary.py
Uses the production shell generator, disposable zsh PTYs, and temporary files.
"""

import fcntl
import os
from pathlib import Path
import pty
import re
import select
import shlex
import signal
import struct
import subprocess
import tempfile
import termios
import time
import unittest

import test_prompt_selection


class ZshCommandOutputBoundaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_prompt_selection.PromptSelectionTests.setUpClass()
        cls.addClassCleanup(test_prompt_selection.PromptSelectionTests.doClassCleanups)

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="zshell-output-boundary-", dir="/tmp")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.user = self.root / "user"
        self.user.mkdir()
        self.pid = self.fd = None
        self.addCleanup(self.close_shell)

    def start_shell(self, config=""):
        (self.user / ".zshrc").write_text(
            "HISTFILE=/dev/null\nPROMPT='BOUNDARY_READY> '; RPROMPT=''; bindkey -e\n" + config
        )
        launch = self.root / f"launch-{time.monotonic_ns()}"
        (launch / "command-tasks").mkdir(parents=True)
        integration = subprocess.check_output([
            str(test_prompt_selection.PromptSelectionTests.helper), "generate", str(launch),
        ], text=True).strip()
        self.integration = Path(integration)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.environ.update(
                HOME=str(self.user), ZDOTDIR=integration, ZSHELL_ORIGINAL_ZDOTDIR=str(self.user),
                TERM="xterm-256color", LC_ALL="en_US.UTF-8",
            )
            os.execv("/bin/zsh", ["zsh", "-dil"])
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        self.read_prompt()

    def close_shell(self):
        if self.fd is None:
            return
        os.close(self.fd)
        try:
            os.kill(self.pid, signal.SIGHUP)
        except ProcessLookupError:
            pass
        os.waitpid(self.pid, 0)
        self.fd = None

    def read_prompt(self):
        output = b""
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if select.select([self.fd], [], [], .05)[0]:
                output += os.read(self.fd, 65536)
            if b"\x1b]133;B\x07" in output:
                while select.select([self.fd], [], [], .05)[0]:
                    output += os.read(self.fd, 65536)
                return output
        self.fail(f"PTY prompt timed out: {output!r}")

    def command_output(self, command, status=0):
        os.write(self.fd, command.encode() + b"\r")
        output = self.read_prompt()
        start = re.search(rb"\x1b]133;C;cmdline_url=[^\x07]*\x07", output)
        self.assertIsNotNone(start, output)
        completions = list(re.finditer(rb"\x1b]133;D;(\d+)\x07", output[start.end():]))
        self.assertEqual(len(completions), 1, output)
        self.assertEqual(int(completions[0][1]), status, output)
        return output[start.end():start.end() + completions[0].start()], output

    def test_plain_percent_and_newline_output_excludes_prompt_decoration(self):
        self.start_shell()
        for command, expected in (
            ("printf 'hello'", b"hello"),
            ("printf 'hello%%'", b"hello%"),
            ("printf 'hello\\n'", b"hello\r\n"),
            (":", b""),
        ):
            with self.subTest(command=command):
                actual, _ = self.command_output(command)
                self.assertEqual(actual, expected)

    def test_custom_mark_hooks_and_exit_status_survive(self):
        self.start_shell(
            "PROMPT_EOL_MARK='%B<end>%b'\n"
            "_fixture_preexec() { print -r -- PREEXEC >> \"$HOME/hooks\"; }\n"
            "_fixture_precmd() { local code=$?; print -r -- PRECMD:$code >> \"$HOME/hooks\"; "
            "print -rn -- \"${PROMPT_EOL_MARK-unset}:${options[promptsp]}\" >| \"$HOME/prompt-mark\"; return $code; }\n"
            "preexec_functions+=(_fixture_preexec)\nprecmd_functions+=(_fixture_precmd)\n"
        )
        actual, rendered = self.command_output("printf 'hello%%'; false", status=1)
        self.assertEqual(actual, b"hello%")
        self.assertIn(b"<end>", rendered)
        self.assertEqual((self.user / "prompt-mark").read_text(), "%B<end>%b:on")
        actual, _ = self.command_output("printf 'again'")
        self.assertEqual(actual, b"again")
        self.assertIn("PRECMD:1", (self.user / "hooks").read_text())
        self.assertEqual((self.user / "hooks").read_text().count("PREEXEC\n"), 2)

    def test_disabled_prompt_options_still_finish_once(self):
        for option in ("promptsp", "promptcr"):
            with self.subTest(option=option):
                self.start_shell(f"unsetopt {option}\n")
                actual, _ = self.command_output("printf 'hello%%'; false", status=1)
                self.assertEqual(actual, b"hello%")
                self.close_shell()

    def test_command_task_emits_one_boundary(self):
        self.start_shell()
        actual, _ = self.command_output("_zshell_command_task fixture printf hello")
        self.assertEqual(actual, b"hello")

    def test_task_under_a_frozen_wrapped_mark_finishes_once(self):
        self.start_shell("_fixture_task() { \"$@\"; printf 'task%%'; return 7; }\n")
        self.command_output("readonly PROMPT_EOL_MARK")
        for task, prepare, options in (
            ("prompt-on", None, "unsetopt promptsp promptcr"),
            ("no-promptsp", "unsetopt promptsp", "setopt promptsp promptcr"),
            ("no-promptcr", "setopt promptsp; unsetopt promptcr", "setopt promptsp promptcr"),
        ):
            with self.subTest(task=task):
                if prepare:
                    self.command_output(prepare)
                actual, _ = self.command_output(f"_zshell_command_task {task} _fixture_task {options}", status=7)
                self.assertEqual(actual, b"task%")
                result = self.integration.parent / "command-tasks" / f"{task}.result"
                fields = result.read_text().rstrip("\n").split("\t")
                self.assertEqual(fields[:4], ["1", task, str(self.pid), "7"])
                self.assertGreaterEqual(int(fields[4]), 0)

    def test_prompt_option_changes_keep_one_completion(self):
        self.start_shell()
        for command in ("unsetopt promptsp; printf hello", "setopt promptsp; printf hello"):
            actual, _ = self.command_output(command)
            self.assertEqual(actual, b"hello")

    def test_reinstall_keeps_one_prefix_and_completion(self):
        self.start_shell("PROMPT_EOL_MARK='<end>'\n")
        for _ in range(3):
            self.command_output("source " + shlex.quote(str(self.integration / ".zshrc")))
            actual, _ = self.command_output("printf 'hello%%'")
            self.assertEqual(actual, b"hello%")

    def test_readonly_mark_keeps_the_prompt_usable(self):
        self.start_shell("readonly PROMPT_EOL_MARK='<fixed>'\n")
        for command, status in (("printf 'hello\\n'", 0), ("false", 1), (":", 0)):
            _, rendered = self.command_output(command, status=status)
            self.assertNotIn(b"read-only", rendered)
            self.assertNotIn(b"readonly variable", rendered)
            self.assertIn(b"BOUNDARY_READY> ", rendered)

    def test_freezing_wrapped_mark_keeps_completions_and_hooks(self):
        self.start_shell(
            "_fixture_preexec() { print PREEXEC >> \"$HOME/hooks\"; }\n"
            "_fixture_precmd() { local code=$?; print PRECMD:$code >> \"$HOME/hooks\"; return $code; }\n"
            "preexec_functions+=(_fixture_preexec)\nprecmd_functions+=(_fixture_precmd)\n"
        )
        for command, expected, status in (
            ("readonly PROMPT_EOL_MARK; printf 'hello%%'; false", b"hello%", 1),
            ("printf again", b"again", 0),
            (":", b"", 0),
        ):
            actual, rendered = self.command_output(command, status=status)
            self.assertEqual(actual, expected)
            self.assertNotIn(b"read-only", rendered)
            self.assertNotIn(b"readonly variable", rendered)
        hooks = (self.user / "hooks").read_text()
        self.assertEqual(hooks.count("PREEXEC\n"), 3)
        self.assertIn("PRECMD:1", hooks)

    def test_user_hooks_keep_order_and_status(self):
        self.start_shell(
            "_fixture_log() { print -r -- \"$1:$2\" >> \"$HOME/order\"; return $2; }\n"
            "preexec() { _fixture_log preexec $?; }\n"
            "_fixture_preexec_first() { _fixture_log preexec-first $?; }\n"
            "_fixture_preexec_second() { _fixture_log preexec-second $?; }\n"
            "precmd() { _fixture_log precmd $?; }\n"
            "_fixture_precmd_first() { _fixture_log precmd-first $?; }\n"
            "_fixture_precmd_second() { _fixture_log precmd-second $?; }\n"
            "preexec_functions=(_fixture_preexec_first _fixture_preexec_second)\n"
            "precmd_functions=(_fixture_precmd_first _fixture_precmd_second)\n"
        )
        (self.user / "order").write_text("")
        actual, _ = self.command_output("printf hello; false", status=1)
        self.assertEqual(actual, b"hello")
        lines = (self.user / "order").read_text().splitlines()
        self.assertEqual([entry.split(":")[0] for entry in lines], [
            "preexec", "preexec-first", "preexec-second", "precmd", "precmd-first", "precmd-second",
        ])
        self.assertEqual(lines[-3:], ["precmd:1", "precmd-first:1", "precmd-second:1"])
        self.assertEqual(len({entry.split(":")[1] for entry in lines[:3]}), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
