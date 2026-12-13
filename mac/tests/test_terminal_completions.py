"""Exercise bundled completion and production startup in disposable zsh PTYs."""

import os
from pathlib import Path
import pty
import select
import shlex
import signal
import subprocess
import tempfile
import time
import unittest

import test_prompt_selection


class TerminalCompletionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_prompt_selection.PromptSelectionTests.setUpClass()
        cls.addClassCleanup(test_prompt_selection.PromptSelectionTests.doClassCleanups)

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="zshell-completions-'")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.user = self.root / "user"
        self.user.mkdir()
        self.launch = self.root / "launch"
        self.launch.mkdir(mode=0o700)
        self.dump = self.root / "dump"
        self.sentinel = self.root / "executed"
        self.pid = self.fd = None
        self.addCleanup(self.close_shell)

    def start(self, configuration="", enabled=True, startup_input=None):
        config = (
            "bindkey -e; PROMPT='READY> '; RPROMPT=''; HISTFILE=/dev/null\n"
            # Keep the system functions and the directory appended by the production shim.
            "fpath=(${fpath:#*/site-functions})\n"
            "autoload -Uz compinit; compinit -D -i\n"
            "_fixture() { compadd alpha bravo; }; compdef _fixture zfixture\n"
            f"zfixture() {{ print ran >| {shlex.quote(str(self.sentinel))}; }}\n"
            "_options_fixture() { _arguments '--format[format]:format:(json yaml)' '*:file:_files'; }; "
            "compdef _options_fixture zoptions\n"
            # A NUL on the PTY acknowledges the completed write, not just file creation.
            f"_dump() {{ print -rn -- \"$BUFFER\"$'\\0'\"$CURSOR\"$'\\0'\"$POSTDISPLAY\" >| {shlex.quote(str(self.dump))} "
            "&& print -rn -- $'\\0'; }\n"
            "zle -N _dump; for map in emacs viins vicmd; do bindkey -M $map '^T' _dump; done\n" + configuration
        )
        if startup_input is not None:
            starting = self.root / "starting"
            release = self.root / "release"
            config = (
                f"print ready >| {shlex.quote(str(starting))}\n"
                f"while [[ ! -f {shlex.quote(str(release))} ]]; do /bin/sleep 0.01; done\n" + config
            )
        (self.user / ".zshrc").write_text(config)
        self.original_config = config
        integration = subprocess.check_output([
            str(test_prompt_selection.PromptSelectionTests.helper), "generate-completions" if enabled else "generate",
            str(self.launch),
        ], text=True).strip()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(self.user)
            os.execve("/bin/zsh", ["zsh", "-dil"], dict(
                HOME=str(self.user), ZDOTDIR=integration, ZSHELL_ORIGINAL_ZDOTDIR=str(self.user),
                PATH="/usr/bin:/bin:/usr/sbin:/sbin", TERM="xterm-256color", LC_ALL="en_US.UTF-8",
            ))
        if startup_input is not None:
            deadline = time.monotonic() + 5
            while not starting.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(starting.exists(), "Shell initialization did not start")
            os.write(self.fd, startup_input.encode())
            release.touch()
        output = self.read_until(b"READY> ")
        self.assertIn(b"READY> ", output)
        self.assertNotIn(b"error", output)
        return output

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

    def read_until(self, expected):
        output = bytearray()
        deadline = time.monotonic() + 5
        while (remaining := deadline - time.monotonic()) > 0:
            if not select.select([self.fd], [], [], remaining)[0]:
                break
            chunk = os.read(self.fd, 65536)
            if not chunk:
                break
            output.extend(chunk)
            if expected in output:
                return bytes(output)
        self.fail(f"Expected {expected!r} from zsh, got {bytes(output)!r}")

    def keys(self, value, expected=None):
        os.write(self.fd, value.encode() if isinstance(value, str) else value)
        if expected is not None:
            return self.read_until(expected)

    def state(self):
        self.dump.unlink(missing_ok=True)
        self.keys(b"\x14", b"\0")
        buffer, cursor, suggestion = self.dump.read_bytes().split(b"\0")
        return buffer.decode(), int(cursor), suggestion.decode()

    def test_input_during_startup_is_not_echoed_before_the_prompt(self):
        output = self.start(startup_input="z")
        self.assertFalse(output.startswith(b"z"), output)
        self.assertEqual(self.state()[0], "z")
        self.keys(b"\x15read -r answer\r", b"\x1b]133;C;")
        self.assertIn(b"echo-restored", self.keys(b"echo-restored", b"echo-restored"))
        self.keys(b"\r", b"READY> ")

    def test_startup_restores_echo_when_line_editing_is_disabled(self):
        self.start("unsetopt zle\n", enabled=False)
        self.assertIn(b"read -r answer", self.keys(b"read -r answer\r", b"\x1b]133;C;"))
        self.assertIn(b"echo-restored", self.keys(b"echo-restored", b"echo-restored"))
        self.keys(b"\r", b"READY> ")

    def test_inline_and_menu_selection_accept_without_execution(self):
        self.start()
        output = self.keys("zfixture ", b"alpha")
        self.assertIn(b"alpha", output)
        self.assertEqual(self.state(), ("zfixture ", 9, "alpha"))
        menu = self.keys(b"\t", b"bravo")
        self.assertIn(b"alpha", menu)
        self.assertIn(b"bravo", menu)
        self.keys(b"\x1b[C\r")
        self.assertEqual(self.state()[0], "zfixture bravo ")
        self.assertFalse(self.sentinel.exists())

    def test_menu_cancel_restores_draft(self):
        self.start()
        for cancel in (b"\x07", b"\x1b"):
            self.keys(b"\x15zfixture ", b"alpha")
            self.keys(b"\t", b"bravo")
            self.keys(cancel)
            self.assertEqual(self.state()[0], "zfixture ")
            self.assertFalse(self.sentinel.exists())

    def test_inline_accept_and_dismiss(self):
        self.start()
        self.keys("zfixture ", b"alpha")
        self.keys(b"\x1b[C")
        self.assertEqual(self.state()[0], "zfixture alpha")
        self.keys(b"\x15zfixture ", b"alpha")
        self.keys(b"\x1b")
        self.assertEqual(self.state()[0::2], ("zfixture ", ""))
        self.keys("b", b"ravo")
        self.assertEqual(self.state()[2], "ravo")

    def test_arguments_use_registered_completion(self):
        self.start()
        self.keys("zoptions --format j", b"son")
        self.assertEqual(self.state()[2], "son")
        self.keys(b"\t")
        self.assertEqual(self.state()[0], "zoptions --format json ")

    def test_unicode_paths_spaces_and_quoting(self):
        self.start()
        for name in ("中文 file.txt", "quote'file.txt", "literal$(touch sentinel).txt"):
            (self.user / name).touch()
        for draft, expected in [
            ("cat 中", "cat 中文\\ file.txt "),
            ("cat '中", "cat '中文 file.txt' "),
            ("cat quote", "cat quote\\'file.txt "),
            ("cat literal", "cat literal\\$\\(touch\\ sentinel\\).txt "),
        ]:
            with self.subTest(draft=draft):
                self.keys(b"\x15")
                self.keys(draft)
                self.keys(b"\t")
                self.assertEqual(self.state()[0], expected)
                self.assertFalse((self.user / "sentinel").exists())

    def test_middle_cursor_completion_preserves_suffix(self):
        self.start()
        self.keys("zoptions --format j --other", b"--other")
        self.keys(b"\x1b[D" * 8)
        self.assertEqual(self.state()[2], "")
        self.keys(b"\t")
        self.assertEqual(self.state()[0].split(), ["zoptions", "--format", "json", "--other"])

    def test_existing_widgets_and_compinit_are_preserved(self):
        self.start("_custom_tab() { LBUFFER+='USER'; }; zle -N _custom_tab; bindkey '^I' _custom_tab\n"
                   "_user_suggest() { POSTDISPLAY='USER_HINT'; }; zle -N user-autosuggest _user_suggest\n"
                   "_user_self() { zle .self-insert; _user_suggest; }; zle -N self-insert _user_self\n")
        self.keys("zfixture ")
        self.assertEqual(self.state()[2], "USER_HINT")
        self.keys(b"\t")
        self.assertEqual(self.state()[0], "zfixture USER")
        self.assertEqual((self.user / ".zshrc").read_text(), self.original_config)
        self.assertFalse((self.user / ".zcompdump").exists())

    def test_disabled_setting_keeps_shell_unchanged(self):
        self.start(enabled=False)
        self.keys("zfixture ", b"zfixture ")
        self.assertEqual(self.state()[2], "")

    def test_shell_completion_is_broad_and_bundled(self):
        self.start(
            "zmodload zsh/parameter\n"
            "_completion_source() {\n"
            "  local fn=$_comps[hello]\n"
            # compinit can record functions_source even for an unloaded autoload stub.
            "  local -a pending=( ${(f)\"$(functions -u +)\"} )\n"
            "  (( ${pending[(Ie)$fn]} )) || LBUFFER=${functions_source[$fn]:A}\n"
            "}\n"
            "zle -N _completion_source; bindkey '^O' _completion_source\n"
        )
        self.keys("hello --ver\t")
        self.assertEqual(self.state()[0], "hello --version ")
        self.keys(b"\x0f")
        bundle = test_prompt_selection.PromptSelectionTests.helper.parent / "ShellIntegration/TerminalCompletions"
        self.assertEqual(self.state()[0], str((bundle / "completions/_hello").resolve()))
        self.keys(b"\x15zfix", b"ture")
        self.assertEqual(self.state()[2], "ture")

    def test_xcode_remote_bundle_declares_every_completion_resource(self):
        mac = Path(__file__).resolve().parents[1]
        resources = mac / "zshell/ShellIntegration/TerminalCompletions"
        files = [resources, resources / "completions", *resources.rglob("*")]
        expected = {"$(SRCROOT)/" + str(path.relative_to(mac)) for path in files}
        declared = set((mac / "scripts/terminal-completions.xcfilelist").read_text().splitlines())
        self.assertEqual(declared, expected)

    def test_control_keys_and_vi_mode(self):
        self.start()
        self.keys("zfixture ", b"alpha")
        self.keys(b"\x01X\x05")
        self.assertTrue(self.state()[0].startswith("Xzfixture "))
        # If SIGINT arrives while the dump widget returns, ZLE can wait for input before redrawing.
        self.keys(b"\x03\x15", b"READY> ")
        self.assertIn(b"READY> ", self.keys(b"bindkey -v\r", b"READY> "))
        self.keys("zfixture ", b"alpha")
        self.keys(b"\t\x1b[C\r")
        self.assertEqual(self.state()[0], "zfixture bravo ")
        self.assertFalse(self.sentinel.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
