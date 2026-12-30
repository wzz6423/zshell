"""Exercise production PTY lifecycle code with real shells and background jobs.

The standalone probe replaces only the renderer mirror; PTYs, process identity,
signals, attachment queues, and session eviction use production Swift code.
--source-ref verifies the regression against an earlier lifecycle implementation.
--built-app links the same checks against a Debug module and real terminal mirror.
All binaries, module caches, process fixtures, and private mux state are disposable.
"""
import argparse
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_file_tree_background import built_app_arguments, compiler_arguments


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source-ref")
parser.add_argument("--built-app", type=Path)
parser.add_argument("--case", choices=("exited", "terminate", "detach", "fork", "fork-live", "recreate", "fd-lifecycle", "identity", "stress", "signals", "shell-liveness",
                                     "local-terminate", "local-fork", "local-fork-exit", "local-exited", "local-identity"), action="append")
options = parser.parse_args()
if options.source_ref and options.built_app:
    raise SystemExit("Choose a historical source probe or an existing Debug app")
cases = options.case or ("exited", "terminate", "detach", "fork", "fork-live", "recreate")
if not options.source_ref and options.case is None:
    cases += ("fd-lifecycle", "identity", "stress", "signals")
    if not options.built_app:
        cases += ("local-terminate", "local-fork", "local-fork-exit", "local-exited", "local-identity")
    else:
        cases += ("shell-liveness",)
if options.built_app is None and "shell-liveness" in cases:
    raise SystemExit("shell-liveness requires --built-app to test PersistentPTY.isShellAlive")
if options.source_ref and any(case in ("identity", "stress", "signals") for case in cases):
    raise SystemExit("Earlier lifecycle implementations do not provide the process identity guard or child signal reset")
if options.source_ref and "local-identity" in cases:
    raise SystemExit("Earlier local teardown implementations do not provide the process identity snapshot")

with tempfile.TemporaryDirectory(prefix="zshell-pty-lifecycle-", dir="/tmp") as directory:
    temporary = Path(directory)
    protocol = (ROOT / "mac/zshell/ZshellAutomationProtocol.swift").read_text()
    identity = (ROOT / "mac/zshell/AgentStatusReporting.swift").read_text()
    support = temporary / "Support.swift"
    support.write_text(protocol[:protocol.index("nonisolated struct ZshellAutomationRequest")]
                       + identity[identity.index("struct ZshellAgentProcessIdentity"):identity.index("struct ZshellAgentReport")]
                       + """
enum CLIError: Error { case message(String) }
struct ZshellTheme { var foreground: UInt32 = 0; var background: UInt32 = 0; var cursor: UInt32 = 0 }
final class PersistentTerminalState {
    init(columns: UInt16, rows: UInt16, theme: ZshellTheme) throws {}
    func feed(_ bytes: Data, answerQueries: Bool) -> Data { Data() }
    func snapshot() throws -> Data { Data() }
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) {}
    func setTheme(_ theme: ZshellTheme) {}
}
""")
    sources = [ROOT / "mac/zshell" / name for name in (
        "PTYMux.swift", "PTYMuxSession.swift", "PTYMuxSessionStore.swift", "PTYMuxObserverFrame.swift",
        "PersistentCLIConnection.swift", "ProcessWorkingDirectory.swift", "TerminalBashShellIntegration.swift",
    )]
    if options.source_ref:
        previous = temporary / "PTYMuxSession.swift"
        previous.write_bytes(subprocess.check_output(
            ["git", "show", f"{options.source_ref}:mac/zshell/PTYMuxSession.swift"], cwd=ROOT))
        sources[sources.index(ROOT / "mac/zshell/PTYMuxSession.swift")] = previous
    local_cases = any(case.startswith("local-") for case in cases)
    if local_cases:
        if options.built_app:
            raise SystemExit("Local teardown source probes run without --built-app; use the surface integration fixture for a Debug app")
        terminal = subprocess.check_output(
            ["git", "show", f"{options.source_ref}:mac/zshell/TerminalSession.swift"], cwd=ROOT).decode() \
            if options.source_ref else (ROOT / "mac/zshell/TerminalSession.swift").read_text()
        # Keep the production close path intact; unrelated UI collaborators are
        # inert so the fixture can own and reap its PTY without a renderer.
        teardown = terminal[terminal.index("    private func beginTeardown("):
                            terminal.index("    private func removeLaunchArtifacts(")]
        teardown = re.sub(r"^        (?:cancelNextCommandNotification\(\)|commandBookmarks\.close\(\)|"
                          r"cancelPromptQueueDispatch\(\)|promptQueueBar\..*|AgentAutomationMonitor\..*|"
                          r"TerminalNotificationService\..*|terminalProfileObservation =.*|promptQueueSettingsObservation =.*|"
                          r"surface\.splitTarget\..*|cancelClipboardPaste\(\)|recordAgentConversation\(.*|"
                          r"AgentTurnReviewStore\..*|TerminalCommandTaskStore\..*|surface\.onBecomeFirstResponder =.*)\n",
                          "", teardown, flags=re.MULTILINE)
        teardown = teardown.replace("    private func beginTeardown(", "    func beginTeardown(")
        local_support = temporary / "TerminalSession.swift"
        local_support.write_text("""import Darwin
import Foundation
@MainActor final class TerminalSession {
    final class Surface {
        var foregroundPid: pid_t?
        var onDetach: (() -> Void)?
        func setSurfaceVisible(_ value: Bool) {}
        func detach() { onDetach?() }
    }
    let surface = Surface()
    var shellPid: pid_t?
    var persistentPTY: Int?
    var teardownTask: Task<Void, Never>?
    var hasExited = false
    var onExited: ((TerminalSession) -> Void)?
    init(pid: pid_t, foreground: pid_t?) {
        shellPid = pid
        surface.foregroundPid = foreground
    }
    func clearAutomationAgentStatus() {}
    func removeLaunchArtifacts() {}
    func releaseSessionResources() {}
""" + teardown + "}\n")
        sources.append(local_support)
    binary = temporary / "lifecycle-tests"
    command = [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-D", "PTY_MUX_STANDALONE",
        "-target", f"{platform.machine()}-apple-macos15.6", "-module-cache-path", str(temporary / "ModuleCache"),
        "-default-isolation", "MainActor", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
        "-warnings-as-errors",
        str(support), *map(str, sources), str(ROOT / "mac/tests/PTYMuxSessionLifecycleTests.swift"), "-o", str(binary),
    ]
    if options.built_app:
        command = compiler_arguments(temporary) + built_app_arguments(options.built_app.resolve())
        command += [str(ROOT / "mac/tests/PTYMuxSessionLifecycleTests.swift"), "-o", str(binary)]
    if not options.source_ref:
        command += ["-D", "PTY_MUX_IDENTITY_TEST"]
    if local_cases:
        command += ["-D", "TERMINAL_SESSION_TEARDOWN_TEST"]
        if "struct PTYSessionProcesses" in (ROOT / "mac/zshell/PTYMuxSession.swift").read_text() and not options.source_ref:
            command += ["-D", "PTY_SESSION_PROCESS_TEST"]
    subprocess.run(command, cwd=ROOT, check=True, timeout=120)
    interposer = None
    if "fd-lifecycle" in cases and not options.built_app:
        probe_c = temporary / "pty_fd_interpose.c"
        probe_c.write_text(r'''
#include <Block.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <util.h>

#define MAX_FD 4096
#define MAX_SOURCES 8192

typedef struct {
    dispatch_source_t source;
    int fd;
    uint64_t generation;
    int is_write;
    int has_cancel_handler;
    int active;
} SourceEntry;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t next_generation = 1;
static uint64_t fd_generation[MAX_FD];
static int fd_active_sources[MAX_FD];
static SourceEntry sources[MAX_SOURCES];
static size_t openptys = 0;
static size_t read_sources = 0;
static size_t write_sources = 0;
static size_t cancel_handlers = 0;
static size_t master_closes = 0;
static size_t early_closes = 0;
static int report_enabled = 0;

static void check_report_enabled(void) {
    const char *enabled = getenv("ZSHELL_TEST_REPORT_PTY_FD_STATS");
    report_enabled = enabled && strcmp(enabled, "1") == 0;
}

__attribute__((constructor)) static void init_stats(void) {
    check_report_enabled();
}

static SourceEntry *find_entry(dispatch_source_t source) {
    for (size_t i = 0; i < MAX_SOURCES; i++) {
        if (sources[i].active && sources[i].source == source) return &sources[i];
    }
    return NULL;
}

static int fixture_openpty(int *amaster, int *aslave, char *name, struct termios *termp, struct winsize *winp) {
    int result = openpty(amaster, aslave, name, termp, winp);
    if (result == 0 && amaster && *amaster >= 0 && *amaster < MAX_FD) {
        pthread_mutex_lock(&lock);
        fd_generation[*amaster] = next_generation++;
        fd_active_sources[*amaster] = 0;
        openptys++;
        pthread_mutex_unlock(&lock);
    }
    return result;
}

static dispatch_source_t fixture_source_create(
    dispatch_source_type_t type, uintptr_t handle, uintptr_t mask, dispatch_queue_t queue
) {
    dispatch_source_t source = dispatch_source_create(type, handle, mask, queue);
    int is_read = (type == DISPATCH_SOURCE_TYPE_READ);
    int is_write = (type == DISPATCH_SOURCE_TYPE_WRITE);
    if (source && (is_read || is_write) && handle < MAX_FD) {
        int fd = (int)handle;
        pthread_mutex_lock(&lock);
        if (fd_generation[fd] != 0) {
            for (size_t i = 0; i < MAX_SOURCES; i++) {
                if (!sources[i].active) {
                    sources[i] = (SourceEntry){
                        .source = source,
                        .fd = fd,
                        .generation = fd_generation[fd],
                        .is_write = is_write,
                        .has_cancel_handler = 0,
                        .active = 1,
                    };
                    fd_active_sources[fd]++;
                    if (is_write) write_sources++;
                    else read_sources++;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&lock);
    }
    return source;
}

static void mark_source_cancelled(dispatch_source_t source) {
    pthread_mutex_lock(&lock);
    SourceEntry *entry = find_entry(source);
    if (entry) {
        if (entry->fd >= 0 && entry->fd < MAX_FD && fd_generation[entry->fd] == entry->generation) {
            if (fd_active_sources[entry->fd] > 0) fd_active_sources[entry->fd]--;
        }
        entry->active = 0;
    }
    pthread_mutex_unlock(&lock);
}

static void fixture_set_cancel_handler(dispatch_source_t source, dispatch_block_t handler) {
    pthread_mutex_lock(&lock);
    SourceEntry *entry = find_entry(source);
    int tracked = entry != NULL;
    if (entry && !entry->has_cancel_handler) {
        entry->has_cancel_handler = 1;
        cancel_handlers++;
    }
    pthread_mutex_unlock(&lock);
    if (!tracked) {
        dispatch_source_set_cancel_handler(source, handler);
        return;
    }
    dispatch_block_t copied = handler ? Block_copy(handler) : NULL;
    dispatch_source_set_cancel_handler(source, ^{
        mark_source_cancelled(source);
        if (copied) {
            copied();
            Block_release(copied);
        }
    });
}

static int fixture_close(int fd) {
    if (fd >= 0 && fd < MAX_FD) {
        pthread_mutex_lock(&lock);
        if (fd_generation[fd] != 0) {
            master_closes++;
            if (fd_active_sources[fd] > 0) {
                early_closes++;
                if (report_enabled) {
                    fprintf(stderr, "pty-fd-early-close fd=%d active=%d\n", fd, fd_active_sources[fd]);
                }
            }
            fd_generation[fd] = 0;
            fd_active_sources[fd] = 0;
        }
        pthread_mutex_unlock(&lock);
    }
    return close(fd);
}

extern int close_nocancel(int) __asm("_close$NOCANCEL");

__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} replacements[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&fixture_openpty, (const void *)&openpty},
    {(const void *)&fixture_source_create, (const void *)&dispatch_source_create},
    {(const void *)&fixture_set_cancel_handler, (const void *)&dispatch_source_set_cancel_handler},
    {(const void *)&fixture_close, (const void *)&close},
    {(const void *)&fixture_close, (const void *)&close_nocancel},
};

__attribute__((destructor)) static void report_stats(void) {
    if (!report_enabled) return;
    size_t leaked_masters = 0;
    pthread_mutex_lock(&lock);
    for (int fd = 0; fd < MAX_FD; fd++) {
        if (fd_generation[fd] != 0) leaked_masters++;
    }
    pthread_mutex_unlock(&lock);
    fprintf(stderr, "pty-fd-stats openptys=%zu read_sources=%zu write_sources=%zu cancel_handlers=%zu master_closes=%zu early_closes=%zu leaked_masters=%zu\n",
            openptys, read_sources, write_sources, cancel_handlers, master_closes, early_closes, leaked_masters);
}
''')
        interposer = temporary / "pty_fd_interpose.dylib"
        subprocess.run([
            "xcrun", "clang", "-dynamiclib", "-fblocks", "-Wall", "-Werror",
            str(probe_c), "-o", str(interposer),
        ], check=True, timeout=30)
    for case in cases:
        home = temporary / case
        home.mkdir()
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith("ZSHELL_") and key != "DYLD_INSERT_LIBRARIES"}
        environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home),
                           ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"))
        if case == "fd-lifecycle" and interposer is not None:
            environment.update(DYLD_INSERT_LIBRARIES=str(interposer), ZSHELL_TEST_REPORT_PTY_FD_STATS="1")
            result = subprocess.run([str(binary), case, str(home)], cwd=ROOT, env=environment,
                                    capture_output=True, text=True, timeout=30)
            sys.stdout.write(result.stdout)
            sys.stderr.write(result.stderr)
            if result.returncode != 0:
                raise subprocess.CalledProcessError(result.returncode, result.args)
            matches = re.findall(
                r"pty-fd-stats openptys=(\d+) read_sources=(\d+) write_sources=(\d+) "
                r"cancel_handlers=(\d+) master_closes=(\d+) early_closes=(\d+) leaked_masters=(\d+)",
                result.stderr,
            )
            if not matches:
                raise AssertionError("missing pty-fd-stats report from interposer")
            openptys, read_sources, write_sources, cancel_handlers, master_closes, early_closes, leaked_masters = map(int, matches[-1])
            total_sources = read_sources + write_sources
            if openptys < 32 or read_sources < openptys or write_sources < 1:
                raise AssertionError(f"unexpected PTY FD coverage: {matches[-1]}")
            if cancel_handlers != total_sources:
                raise AssertionError(f"expected cancel handler on every master DispatchSource: {matches[-1]}")
            if early_closes != 0:
                raise AssertionError(f"master FD closed before DispatchSource cancel handlers ran: {matches[-1]}")
            if master_closes != openptys or leaked_masters != 0:
                raise AssertionError(f"master FD close count mismatch or leak: {matches[-1]}")
            print(f"PASS: verified cancel-handler-deferred close(master) ({matches[-1]})")
        else:
            subprocess.run([str(binary), case, str(home)], cwd=ROOT, env=environment, check=True, timeout=30)
