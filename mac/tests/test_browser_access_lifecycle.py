"""Regression checks for BrowserAccessServer start/stop races and refresh re-entrancy.

Compiles the real BrowserAccessServer.swift with strict compiler flags matching
test_browser_access_write.py. No Cargo, Xcode, or live daemon is required.
"""

import json
import os
from pathlib import Path
import platform
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

sys.dont_write_bytecode = True
from test_browser_access import WebSocket


ROOT = Path(__file__).resolve().parents[2]


SUPPORT = r"""
import Darwin
import Foundation
import Network

nonisolated enum AppLocalization {
    static let current = Selection()
    struct Selection { let identifier = "en" }
}

nonisolated struct BrowserAccessCertificate {
    let fingerprint = ""
    let pem = Data()
    func parameters(interface: BrowserAccessInterface) throws -> NWParameters { .tcp }
}

nonisolated enum PTYMuxCommandLine {
    static func exchange(method: String, params: [String: ZshellJSONValue] = [:], timeout: TimeInterval = 2) throws -> PTYMuxResponse {
        throw PTYMuxError.message("The lifecycle fixture does not talk to a mux daemon.")
    }
}

nonisolated final class LifecycleState: @unchecked Sendable {
    private let lock = NSLock()
    private var publishes = 0
    private var providerCalls = 0
    private var sessions: [BrowserAccessSession] = []
    private var localURL: URL?
    private var pendingIDs: [UUID] = []
    private var restartError: String?

    func recordPublish(_ snapshot: BrowserAccessServerSnapshot) {
        lock.lock()
        publishes += 1
        localURL = snapshot.localURL
        pendingIDs = snapshot.pending.map(\.id)
        lock.unlock()
    }

    func setSessions(_ value: [BrowserAccessSession]) {
        lock.lock()
        sessions = value
        lock.unlock()
    }

    func readSessions() -> [BrowserAccessSession] {
        lock.lock()
        defer { lock.unlock() }
        providerCalls += 1
        return sessions
    }

    func setRestartError(_ message: String) {
        lock.lock()
        restartError = message
        lock.unlock()
    }

    func snapshot() -> (publishes: Int, providerCalls: Int, localURL: URL?, pendingID: UUID?, restartError: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (publishes, providerCalls, localURL, pendingIDs.first, restartError)
    }
}

@main
struct BrowserAccessLifecycleHarness {
    @MainActor static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        guard arguments.count >= 4 else {
            throw BrowserAccessError.message("usage: harness <mode> <directory> <port> [restart-port]")
        }
        let mode = arguments[1]
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        guard let port = Int(arguments[3]) else {
            throw BrowserAccessError.message("invalid port")
        }
        let state = LifecycleState()

        switch mode {
        case "stop-during-start":
            let server = try BrowserAccessServer(
                directory: directory.appendingPathComponent("authorization"),
                assets: [:],
                sessions: { state.readSessions() },
                changed: { snapshot in state.recordPublish(snapshot) },
                refreshInterval: .milliseconds(40))
            server.beforeStartTimer = {
                await server.stop().value
            }
            var cancelled = false
            do {
                try await server.start(interface: .loopback, port: port, certificate: nil, translations: [:])
            } catch is CancellationError {
                cancelled = true
            }
            guard cancelled else {
                throw BrowserAccessError.message("Expected CancellationError when stop ran before timer setup.")
            }
            guard !server.hasActiveRefreshTimer else {
                throw BrowserAccessError.message("Expected no active refresh timer after cancelled start.")
            }
            server.queue.sync {}
            let afterStop = state.snapshot().publishes
            try await Task.sleep(for: .milliseconds(200))
            server.queue.sync {}
            let afterWait = state.snapshot().publishes
            guard afterWait == afterStop else {
                throw BrowserAccessError.message("Publish count increased from \(afterStop) to \(afterWait) after stop.")
            }
            output(["ok": true, "publishesAfterStop": afterStop, "publishesAfterWait": afterWait])

        case "restart-during-stale-start":
            guard arguments.count == 5, let restartPort = Int(arguments[4]) else {
                throw BrowserAccessError.message("missing restart port")
            }
            let server = try BrowserAccessServer(
                directory: directory.appendingPathComponent("authorization"),
                assets: [:],
                sessions: { state.readSessions() },
                changed: { snapshot in state.recordPublish(snapshot) },
                refreshInterval: .milliseconds(40))
            server.beforeStartTimer = {
                server.beforeStartTimer = nil
                await server.stop().value
                do {
                    try await server.start(interface: .loopback, port: restartPort, certificate: nil, translations: [:])
                } catch {
                    state.setRestartError(String(describing: error))
                }
            }
            var cancelled = false
            do {
                try await server.start(interface: .loopback, port: port, certificate: nil, translations: [:])
            } catch is CancellationError {
                cancelled = true
            }
            guard cancelled else {
                throw BrowserAccessError.message("Expected stale start to throw CancellationError.")
            }
            let info = state.snapshot()
            if let restartError = info.restartError {
                throw BrowserAccessError.message("Replacement start failed: \(restartError)")
            }
            guard server.hasActiveRefreshTimer else {
                throw BrowserAccessError.message("Expected replacement start to keep its refresh timer active.")
            }
            guard let localURL = info.localURL else {
                throw BrowserAccessError.message("Expected replacement start to publish a local URL.")
            }
            output(["type": "ready", "url": localURL.absoluteString])
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                while let line = readLine() {
                    if line == "quit" {
                        done.signal()
                        return
                    }
                }
                done.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    done.wait()
                    continuation.resume()
                }
            }
            await server.stop().value

        case "no-reentrant-refresh":
            let sessionA = BrowserAccessSession(id: UUID(), project: "Alpha", title: "One")
            let sessionB = BrowserAccessSession(id: UUID(), project: "Beta", title: "Two")
            let server = try BrowserAccessServer(
                directory: directory.appendingPathComponent("authorization"),
                assets: [:],
                sessions: { state.readSessions() },
                changed: { snapshot in state.recordPublish(snapshot) },
                refreshInterval: .seconds(60))
            try await server.start(interface: .loopback, port: port, certificate: nil, translations: [:])
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                server.queue.sync {}
                if state.snapshot().publishes >= 2 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            server.queue.sync {}
            let initial = state.snapshot()
            guard initial.publishes >= 2, let localURL = initial.localURL else {
                throw BrowserAccessError.message("Server did not finish initial startup refresh.")
            }
            output([
                "type": "ready",
                "url": localURL.absoluteString,
                "sessionA": sessionA.id.uuidString,
                "sessionB": sessionB.id.uuidString,
            ])
            DispatchQueue.global(qos: .utility).async {
                while let line = readLine() {
                    let parts = line.split(separator: " ")
                    switch parts.first {
                    case "approve":
                        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { continue }
                        server.approve(id) { error in
                            output(["type": "approved", "error": error ?? ""])
                        }
                    case "pending":
                        server.queue.sync {
                            output(["type": "pending", "id": state.snapshot().pendingID?.uuidString ?? ""])
                        }
                    case "sessions":
                        if parts.count == 2, parts[1] == "a" {
                            state.setSessions([sessionA])
                        } else if parts.count == 2, parts[1] == "ab" {
                            state.setSessions([sessionA, sessionB])
                        } else {
                            state.setSessions([])
                        }
                        output(["type": "sessions_set"])
                    case "counts":
                        server.queue.sync {
                            let snap = state.snapshot()
                            output([
                                "type": "counts",
                                "publishes": snap.publishes,
                                "providerCalls": snap.providerCalls,
                            ])
                        }
                    case "quit":
                        Task {
                            await server.stop().value
                            Darwin.exit(0)
                        }
                        return
                    default:
                        break
                    }
                }
            }
            while true { try await Task.sleep(for: .seconds(30)) }

        default:
            throw BrowserAccessError.message("unknown mode \(mode)")
        }
    }

    nonisolated static func output(_ value: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: value)
        FileHandle.standardOutput.write(data + Data([10]))
    }
}
"""


def compiler_arguments(temporary):
    return [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-default-isolation", "MainActor",
        "-enable-upcoming-feature", "MemberImportVisibility",
        "-warnings-as-errors",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "ModuleCache"),
    ]


def compile_harness(temporary):
    protocol = (ROOT / "mac/zshell/ZshellAutomationProtocol.swift").read_text()
    (temporary / "JSON.swift").write_text(protocol[:protocol.index("nonisolated struct ZshellAutomationRequest:")])
    mux = (ROOT / "mac/zshell/PTYMux.swift").read_text()
    (temporary / "Mux.swift").write_text(mux[:mux.index("private final class PTYMuxDaemon")])
    (temporary / "LifecycleSupport.swift").write_text(SUPPORT)
    binary = temporary / "browser-access-lifecycle"
    sources = ["BrowserAccessProtocol", "BrowserAccessAuthorization", "PTYMuxObserverFrame",
               "BrowserAccessMuxBridge", "BrowserAccessServer"]
    subprocess.run(
        compiler_arguments(temporary) + [str(temporary / name) for name in
            ["JSON.swift", "Mux.swift", "LifecycleSupport.swift"]] +
        [str(ROOT / "mac/zshell" / (name + ".swift")) for name in sources] + ["-o", str(binary)],
        cwd=ROOT, check=True, timeout=120,
    )
    return binary


def free_port_base():
    # localPorts(for: p) starts probing at p + 1, so return port - 1.
    while True:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        if 1025 <= port <= 65534:
            return port - 1


def receive_json(ws, timeout=5):
    ws.socket.settimeout(timeout)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        opcode, payload = ws.receive()
        if opcode == 1:
            return json.loads(payload)
    raise AssertionError("Timed out waiting for WebSocket JSON message")


def test_stop_during_start(binary, root):
    state = root / "stop-during-start"
    state.mkdir()
    result = subprocess.run(
        [str(binary), "stop-during-start", str(state), str(free_port_base())],
        capture_output=True, text=True, timeout=15,
    )
    assert result.returncode == 0, f"stdout={result.stdout!r} stderr={result.stderr!r}"
    payload = json.loads(result.stdout.strip())
    assert payload["ok"] is True
    assert payload["publishesAfterWait"] == payload["publishesAfterStop"]
    print(f"stop during start threw CancellationError and stopped timer (publishes={payload['publishesAfterStop']})")


def test_half_close_http_request(url):
    from urllib.parse import urlparse

    endpoint = urlparse(url)
    request = (
        f"GET /api/info HTTP/1.1\r\n"
        f"Host: {endpoint.netloc}\r\n"
        f"Connection: close\r\n\r\n"
    ).encode()
    # Repeat so TCP coalesces the request payload and FIN into one NWConnection receive callback.
    for attempt in range(20):
        with socket.create_connection((endpoint.hostname, endpoint.port), timeout=3) as client:
            client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            client.settimeout(3)
            client.sendall(request)
            client.shutdown(socket.SHUT_WR)
            chunks = []
            while True:
                data = client.recv(4096)
                if not data:
                    break
                chunks.append(data)
        response = b"".join(chunks)
        assert response.startswith(b"HTTP/1.1 200 OK\r\n"), (
            f"half-closed HTTP request failed on attempt {attempt + 1}: {response!r}"
        )
        head, separator, body = response.partition(b"\r\n\r\n")
        assert separator, f"missing header terminator on attempt {attempt + 1}: {response!r}"
        headers = {
            line.split(":", 1)[0].strip().lower(): line.split(":", 1)[1].strip()
            for line in head.decode("iso-8859-1").split("\r\n")[1:]
            if ":" in line
        }
        assert len(body) == int(headers["content-length"]), (
            f"truncated body on attempt {attempt + 1}: expected {headers['content-length']}, got {len(body)}"
        )
        payload = json.loads(body)
        assert payload["local"] is True, payload
    print("half-closed HTTP requests returned 200 OK with full JSON response (20/20)")


def test_restart_during_stale_start(binary, root):
    state = root / "restart-during-stale-start"
    state.mkdir()
    first_port = free_port_base()
    second_port = free_port_base()
    while second_port == first_port:
        second_port = free_port_base()
    process = subprocess.Popen(
        [str(binary), "restart-during-stale-start", str(state), str(first_port), str(second_port)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
    )
    try:
        line = process.stdout.readline()
        assert line, f"harness exited early: {process.stderr.read()}"
        url = json.loads(line)["url"].rstrip("/")
        with urllib.request.urlopen(url + "/api/info", timeout=3) as response:
            assert response.status == 200
            info = json.load(response)
            assert info["local"] is True
        test_half_close_http_request(url)
        process.stdin.write("quit\n")
        process.stdin.flush()
        process.wait(timeout=5)
        assert process.returncode == 0, process.stderr.read()
        print(f"stale start threw CancellationError while replacement kept serving {url}/api/info")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)


def test_no_reentrant_refresh(binary, root):
    state = root / "no-reentrant-refresh"
    state.mkdir()
    process = subprocess.Popen(
        [str(binary), "no-reentrant-refresh", str(state), str(free_port_base())],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
    )
    events = queue.Queue()
    reader = threading.Thread(target=lambda: [events.put(json.loads(line)) for line in process.stdout], daemon=True)
    reader.start()
    sockets = []

    def event(kind, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = events.get(timeout=max(0.001, deadline - time.monotonic()))
            if value["type"] == kind:
                return value
        raise AssertionError(f"Did not receive event {kind}")

    def command(value):
        process.stdin.write(value + "\n")
        process.stdin.flush()

    try:
        ready = event("ready")
        url = ready["url"].rstrip("/")
        session_a = ready["sessionA"]
        session_b = ready["sessionB"]

        def post(path, body):
            request = urllib.request.Request(
                url + path, data=json.dumps(body).encode(), method="POST",
                headers={"Content-Type": "application/json", "Origin": url},
            )
            with urllib.request.urlopen(request, timeout=3) as response:
                return json.load(response)

        pairing = post("/api/pair", {"name": "Lifecycle probe"})
        command("pending")
        pending_id = event("pending")["id"]
        assert pending_id
        command("approve " + pending_id)
        assert not event("approved")["error"]
        token = post("/api/pair/status", {"ticket": pairing["ticket"]})["token"]
        assert token

        command("sessions a")
        event("sessions_set")
        command("counts")
        base1 = event("counts")

        ws1 = WebSocket(url)
        sockets.append(ws1)
        assert ws1.upgraded
        ws1.send({"type": "authenticate", "token": token})
        assert receive_json(ws1)["type"] == "authenticated"
        first_list = receive_json(ws1)
        assert first_list["type"] == "sessions" and first_list["sessions"] == []
        updated_a = receive_json(ws1)
        assert updated_a["type"] == "sessions" and [item["id"] for item in updated_a["sessions"]] == [session_a]

        time.sleep(0.1)
        command("counts")
        after1 = event("counts")
        assert after1["providerCalls"] - base1["providerCalls"] == 1, (base1, after1)
        assert after1["publishes"] - base1["publishes"] == 1, (base1, after1)

        command("sessions ab")
        event("sessions_set")
        command("counts")
        base2 = event("counts")

        ws2 = WebSocket(url)
        sockets.append(ws2)
        assert ws2.upgraded
        ws2.send({"type": "authenticate", "token": token})
        assert receive_json(ws2)["type"] == "authenticated"
        ws2_initial = receive_json(ws2)
        assert ws2_initial["type"] == "sessions" and [item["id"] for item in ws2_initial["sessions"]] == [session_a]
        ws2_updated = receive_json(ws2)
        assert ws2_updated["type"] == "sessions" and [item["id"] for item in ws2_updated["sessions"]] == [session_a, session_b]
        ws1_updated = receive_json(ws1)
        assert ws1_updated["type"] == "sessions" and [item["id"] for item in ws1_updated["sessions"]] == [session_a, session_b]

        time.sleep(0.1)
        command("counts")
        after2 = event("counts")
        assert after2["providerCalls"] - base2["providerCalls"] == 1, (base2, after2)
        assert after2["publishes"] - base2["publishes"] == 1, (base2, after2)
        print("session list changes delivered to all clients with exactly one refresh and one publish per trigger")
    finally:
        for ws in sockets:
            ws.close()
        if process.poll() is None:
            command("quit")
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        reader.join(timeout=3)
        assert process.returncode == 0, process.stderr.read()


def main():
    with tempfile.TemporaryDirectory(prefix="zshell-browser-access-lifecycle-", dir="/tmp") as directory:
        root = Path(directory)
        binary = compile_harness(root)
        test_stop_during_start(binary, root)
        test_restart_during_stale_start(binary, root)
        test_no_reentrant_refresh(binary, root)


if __name__ == "__main__":
    main()
