import AppKit
import CryptoKit
import Darwin
@testable import zshell

@main
struct RemoteServerManagementTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let executable = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let sharingOnly = CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "--sharing-only"
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            precondition(condition(), label)
            checks += 1
            print("PASS \(label)")
        }
        if !sharingOnly {
            let address = CommandLine.arguments[3]
            let legacy = Data(
                "{\"id\":\"\(UUID())\",\"name\":\"legacy\",\"address\":\"ssh://example.com\",\"serverPath\":\"~/.local/bin/zshell-server\"}"
                    .utf8)
            let decoded = try JSONDecoder().decode(RemoteHost.self, from: legacy)
            expect(decoded.serverPath == "~/.local/bin/zshell-server", "old host configurations retain their server path")
            let remote = try RemoteHost(name: "Remote", address: address, serverPath: "/home/dev/server")
            let roundTrip = try JSONDecoder().decode(RemoteHost.self, from: JSONEncoder().encode(remote))
            expect(roundTrip == remote, "host and absolute executable path persist")
            do {
                _ = try RemoteHost(name: "invalid", address: address, serverPath: "relative")
                preconditionFailure("relative executable accepted")
            } catch { checks += 1 }
            let legacyEndpoint = try JSONDecoder().decode(SSHEndpoint.self, from: Data("{\"host\":\"example.com\"}".utf8))
            expect(legacyEndpoint.destination == "example.com", "old SSH projects retain their destination")
            expect(
                RemoteHostTransport.isTailnetAddress("100.64.0.10") && !RemoteHostTransport.isTailnetAddress("127.0.0.1"),
                "GUI sharing accepts only Tailscale numeric ranges")

            let installPath = root.appendingPathComponent("remote server 'quoted'/zshell-server").path
            let host = try RemoteHost(name: "Installer fixture", address: address, serverPath: installPath)
            let target = try RemoteServerInstaller.inspect(host: host)
            expect(
                target.platform == "macos" && target.architecture == "aarch64" && target.installed == nil,
                "SSH platform inspection works before installation")
            let version = try RemoteServerInstaller.install(host: host, target: target, executable: executable)
            expect(
                version.platform == target.platform && version.architecture == target.architecture,
                "GUI service uploads and validates a production server")
            let before = try Data(contentsOf: URL(fileURLWithPath: installPath))
            let sourceBytes = try Data(contentsOf: executable)
            expect(before == sourceBytes, "atomic installation preserves every executable byte")
            let bad = root.appendingPathComponent("incompatible-server")
            try Data(
                "#!/bin/sh\nprintf '%s\\n' '{\"version\":\"0.1.0\",\"protocolVersion\":1,\"platform\":\"linux\",\"architecture\":\"x86_64\"}'\n"
                    .utf8
            ).write(to: bad)
            do {
                _ = try RemoteServerInstaller.install(host: host, target: target, executable: bad)
                preconditionFailure("incompatible server installed")
            } catch { checks += 1 }
            let afterFailure = try Data(contentsOf: URL(fileURLWithPath: installPath))
            expect(afterFailure == before, "incompatible installation leaves the old server intact")
            let corrupt = root.appendingPathComponent("corrupt-server")
            try Data([0, 255, 0, 255]).write(to: corrupt)
            do {
                _ = try RemoteServerInstaller.install(host: host, target: target, executable: corrupt)
                preconditionFailure("corrupt server installed")
            } catch { checks += 1 }
            let afterCorruptUpload = try Data(contentsOf: URL(fileURLWithPath: installPath))
            expect(
                afterCorruptUpload == before,
                "unexecutable installation leaves the previous server intact")
            let parent = URL(fileURLWithPath: installPath).deletingLastPathComponent()
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            expect(leftovers == ["zshell-server"], "failed and successful uploads remove their temporary executable")
            let inspected = try RemoteServerInstaller.inspect(host: host)
            expect(inspected.installed == version, "GUI inspection reads the installed server version")
            let second = try RemoteServerInstaller.install(host: host, target: inspected, executable: executable)
            expect(second == version, "existing server updates through the same verified atomic path")
            try Data([0, 255, 0, 255]).write(to: URL(fileURLWithPath: installPath))
            let brokenTarget = try RemoteServerInstaller.inspect(host: host)
            expect(
                brokenTarget.platform == target.platform && brokenTarget.installed == nil,
                "a corrupt installed server still permits platform inspection")
            let repaired = try RemoteServerInstaller.install(host: host, target: brokenTarget, executable: executable)
            expect(repaired == version, "the installer repairs a corrupt existing server")

            let directoryDestination = root.appendingPathComponent("existing server directory", isDirectory: true)
            try FileManager.default.createDirectory(at: directoryDestination, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: directoryDestination.appendingPathComponent("sentinel"))
            let directoryHost = try RemoteHost(name: "Directory destination", address: address, serverPath: directoryDestination.path)
            var directoryRejected = false
            do { _ = try RemoteServerInstaller.install(host: directoryHost, target: target, executable: executable) } catch {
                directoryRejected = true
            }
            expect(directoryRejected, "installation rejects an existing directory destination")
            let directoryContents = try FileManager.default.contentsOfDirectory(atPath: directoryDestination.path)
            expect(directoryContents == ["sentinel"], "rejected directory installation leaves no executable inside it")

            let symlinkDestination = root.appendingPathComponent("server symlink")
            try FileManager.default.createSymbolicLink(at: symlinkDestination, withDestinationURL: URL(fileURLWithPath: installPath))
            let symlinkHost = try RemoteHost(name: "Symlink destination", address: address, serverPath: symlinkDestination.path)
            var symlinkRejected = false
            do { _ = try RemoteServerInstaller.install(host: symlinkHost, target: target, executable: executable) } catch {
                symlinkRejected = true
            }
            expect(symlinkRejected, "installation rejects a symlink destination")
            let symlinkTarget = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkDestination.path)
            expect(symlinkTarget == installPath, "rejected symlink installation preserves the link")
            let afterSymlinkRejection = try Data(contentsOf: URL(fileURLWithPath: installPath))
            expect(afterSymlinkRejection == before, "rejected symlink installation preserves the previous executable")
        }

        let share = LocalRemoteSharing(stateURL: root.appendingPathComponent("sharing-state"))
        expect(share.endpoint == nil && !share.isRunning, "local sharing starts explicitly off")
        do {
            try await share.start(port: 7373, allowedUsers: ["*"], executable: executable)
            preconditionFailure("wildcard sharing allowed")
        } catch { checks += 1 }
        expect(share.endpoint == nil && !share.isRunning, "invalid sharing authorization starts no process")
        share.stop()
        expect(!share.isRunning, "stopping inactive sharing is harmless")

        // Verify LocalRemoteSharing.stop() waits for the daemon's shutdown grace period
        // so Session::terminate()'s SIGHUP -> SIGKILL escalation kills HUP-ignoring sessions.
        let shareState = root.appendingPathComponent("sharing-grace-state", isDirectory: true)
        let shareProject = root.appendingPathComponent("sharing-grace-project", isDirectory: true)
        try FileManager.default.createDirectory(at: shareProject, withIntermediateDirectories: true)
        let pidFile = root.appendingPathComponent("sleeper.pid")
        let wrapper = root.appendingPathComponent("zshell-server-sharing-wrapper")
        let pathEncoder = JSONEncoder()
        pathEncoder.outputFormatting = [.withoutEscapingSlashes]
        let escapedExecutable = String(decoding: try pathEncoder.encode(executable.path), as: UTF8.self)
        let wrapperScript = """
            #!/usr/bin/python3
            import os, sys
            real = \(escapedExecutable)
            args = sys.argv[1:]
            if args and args[0] == "serve":
                filtered = ["serve"]
                index = 1
                while index < len(args):
                    if args[index] in ("--listen", "--allow-user"):
                        index += 2
                    else:
                        filtered.append(args[index])
                        index += 1
                args = filtered
            os.execv(real, [real, *args])
            """
        try Data(wrapperScript.utf8).write(to: wrapper)
        chmod(wrapper.path, 0o755)
        let graceShare = LocalRemoteSharing(stateURL: shareState)
        var sleeperPID: pid_t = 0
        defer {
            if sleeperPID > 0 { _ = Darwin.kill(sleeperPID, SIGKILL) }
            _ = graceShare.stop()
        }
        do {
            try await graceShare.start(port: 7373, allowedUsers: ["alice@example.com"], executable: wrapper)
        } catch {
            let logURL = shareState.appendingPathComponent("sharing.log")
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? "<no sharing.log>"
            fputs("sharing.log:\n\(logText)\n", stderr)
            throw error
        }
        expect(graceShare.isRunning && graceShare.endpoint != nil, "local sharing starts with fake tailscale and daemon wrapper")
        let created = try BoundedProcessRunner.run(
            executableURL: executable,
            arguments: [
                "create", "--state", shareState.path, "--project", shareProject.path,
                "--", "/bin/sh", "-c", "trap \"\" HUP; echo $$ > \"$1\"; exec sleep 60", "sh", pidFile.path,
            ],
            timeout: 5, outputLimit: 4096)
        expect(created.terminationStatus == 0 && !created.timedOut, "created HUP-ignoring remote session")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                let parsed = pid_t(text), parsed > 0, Darwin.kill(parsed, 0) == 0
            {
                sleeperPID = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        expect(sleeperPID > 0, "HUP-ignoring sleeper process started")
        let stopTask = graceShare.stop()
        await stopTask?.value
        let aliveResult = Darwin.kill(sleeperPID, 0)
        let aliveErrno = errno
        expect(
            aliveResult != 0 && aliveErrno == ESRCH,
            "sharing stop waits for daemon grace window so HUP-ignoring session exits (errno=\(aliveErrno))")
        sleeperPID = 0

        // Early daemon exit must abort readiness polling promptly instead of spinning 8 s.
        let earlyExitWrapper = root.appendingPathComponent("zshell-server-early-exit")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: earlyExitWrapper)
        chmod(earlyExitWrapper.path, 0o755)
        let earlyShare = LocalRemoteSharing(stateURL: root.appendingPathComponent("sharing-early-exit-state", isDirectory: true))
        defer { _ = earlyShare.stop() }
        let clock = ContinuousClock()
        let earlyStart = clock.now
        var earlyFailed = false
        do {
            try await earlyShare.start(port: 7373, allowedUsers: ["alice@example.com"], executable: earlyExitWrapper)
        } catch {
            earlyFailed = true
        }
        let earlyElapsed = clock.now - earlyStart
        expect(earlyFailed, "early daemon exit fails start()")
        expect(earlyElapsed < .seconds(2), "early daemon exit aborts readiness poll quickly (elapsed=\(earlyElapsed))")
        expect(
            !earlyShare.isRunning && earlyShare.endpoint == nil && earlyShare.message != nil,
            "early daemon exit leaves sharing stopped with a failure message")

        // A stale start() cancelled by stop() + replacement start() must not stop or clobber the replacement daemon.
        let raceState = root.appendingPathComponent("sharing-race-state", isDirectory: true)
        let stallPIDFile = root.appendingPathComponent("stall.pid")
        let escapedStallPIDFile = String(decoding: try pathEncoder.encode(stallPIDFile.path), as: UTF8.self)
        let stallWrapper = root.appendingPathComponent("zshell-server-stall-wrapper")
        let stallScript = """
            #!/usr/bin/python3
            import os, signal, sys, time
            args = sys.argv[1:]
            if args and args[0] == "serve":
                signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
                with open(\(escapedStallPIDFile), "w") as handle:
                    handle.write(str(os.getpid()))
                while True:
                    time.sleep(1)
            sys.exit(1)
            """
        try Data(stallScript.utf8).write(to: stallWrapper)
        chmod(stallWrapper.path, 0o755)
        let raceShare = LocalRemoteSharing(stateURL: raceState)
        var stallPID: pid_t = 0
        var replacementPID: pid_t = 0
        defer {
            if stallPID > 0 { _ = Darwin.kill(stallPID, SIGKILL) }
            if replacementPID > 0 { _ = Darwin.kill(replacementPID, SIGKILL) }
            _ = raceShare.stop()
        }
        let start1 = Task { @MainActor () -> Error? in
            do {
                try await raceShare.start(port: 7373, allowedUsers: ["alice@example.com"], executable: stallWrapper)
                return nil
            } catch {
                return error
            }
        }
        let stallDeadline = Date().addingTimeInterval(5)
        while Date() < stallDeadline {
            if let text = try? String(contentsOf: stallPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                let parsed = pid_t(text), parsed > 0, Darwin.kill(parsed, 0) == 0, raceShare.isRunning
            {
                stallPID = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        expect(raceShare.isRunning && stallPID > 0, "stalling start launched its daemon process")
        let cancelStart = clock.now
        let staleStopTask = raceShare.stop()
        do {
            try await raceShare.start(port: 7373, allowedUsers: ["alice@example.com"], executable: wrapper)
        } catch {
            let logURL = raceState.appendingPathComponent("sharing.log")
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? "<no sharing.log>"
            fputs("race sharing.log:\n\(logText)\n", stderr)
            throw error
        }
        let replacementStatus = try BoundedProcessRunner.run(
            executableURL: executable, arguments: ["status", "--state", raceState.path], timeout: 2, outputLimit: 4096)
        if replacementStatus.terminationStatus == 0, !replacementStatus.timedOut,
            let statusObject = try? JSONSerialization.jsonObject(with: Data(replacementStatus.output.stdout.utf8)) as? [String: Any],
            let pidNumber = statusObject["daemonPID"] as? NSNumber
        {
            replacementPID = pidNumber.int32Value
        }
        let start1Error = await start1.value
        let cancelElapsed = clock.now - cancelStart
        await staleStopTask?.value
        expect(start1Error == nil, "cancelled stale start exits without throwing")
        expect(cancelElapsed < .seconds(2), "cancelled stale start settles promptly (elapsed=\(cancelElapsed))")
        expect(
            raceShare.isRunning && raceShare.endpoint != nil && raceShare.message == nil,
            "stale start does not clobber replacement sharing state")
        expect(
            replacementPID > 0 && Darwin.kill(replacementPID, 0) == 0,
            "stale start does not terminate replacement daemon process")
        let stallAlive = Darwin.kill(stallPID, 0)
        let stallErrno = errno
        expect(stallAlive != 0 && stallErrno == ESRCH, "stale daemon process exited after stop (errno=\(stallErrno))")
        stallPID = 0
        let finalStopTask = raceShare.stop()
        await finalStopTask?.value
        replacementPID = 0

        print("\(checks) host management checks passed")
    }
}
