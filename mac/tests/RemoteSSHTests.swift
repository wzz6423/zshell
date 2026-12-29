import Darwin
import Foundation

@main
struct RemoteSSHTests {
    static func main() throws {
        var passed = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            passed += 1
        }

        let endpoint = try SSHEndpoint(
            host: "example.com",
            user: "dev",
            port: 2222
        )
        expect(endpoint.destination == "dev@example.com", "destination")
        let quotedTerminal = try endpoint.terminalArguments(remoteDirectory: "/srv/a'b")
        expect(
            quotedTerminal.suffix(4)
                == ["-t", "--", "dev@example.com", "cd -- '/srv/a'\\''b' && exec \"${SHELL:-/bin/sh}\" -l"],
            "terminal argv quotes the remote directory"
        )
        // A leading tilde must stay unquoted so the remote shell expands it.
        let tildeTerminal = try endpoint.terminalArguments(remoteDirectory: "~/my repo")
        expect(
            tildeTerminal.suffix(4)
                == ["-t", "--", "dev@example.com", "cd -- ~/'my repo' && exec \"${SHELL:-/bin/sh}\" -l"],
            "terminal argv expands a tilde remote directory"
        )
        let plainTerminal = try endpoint.terminalArguments(remoteDirectory: nil)
        expect(
            plainTerminal.suffix(3) == ["-t", "--", "dev@example.com"],
            "terminal argv separates options from destination"
        )
        let transport = try endpoint.transportArguments(
            connectTimeout: 2.1,
            command: ["printf", "%s", "a'b"]
        )
        expect(transport.contains("BatchMode=yes"), "batch mode")
        expect(transport.contains("NumberOfPasswordPrompts=0"), "password prompts disabled")
        expect(transport.contains("StrictHostKeyChecking=yes"), "unknown hosts rejected")
        expect(transport.contains("ConnectTimeout=3"), "connect timeout rounded up")
        expect(transport.suffix(3) == ["--", "dev@example.com", "'printf' '%s' 'a'\\''b'"], "command quoted")
        let forwarding = try endpoint.forwardingArguments(controlPath: "/tmp/control", connectTimeout: 2)
        expect(
            forwarding.suffix(3) == ["-N", "--", "dev@example.com"],
            "forwarding argv separates options from destination"
        )

        let passwordAuthentication = SSHAuthentication.password
        let passwordArguments = try endpoint.transportArguments(
            connectTimeout: 2,
            command: [":"],
            authentication: passwordAuthentication
        )
        expect(passwordArguments.contains("BatchMode=no"), "password auth enables askpass")
        expect(
            passwordArguments.contains("PreferredAuthentications=password,keyboard-interactive"),
            "password auth is explicit"
        )
        let privateKeyArguments = try endpoint.terminalArguments(
            remoteDirectory: nil,
            authentication: .privateKeyPath("/tmp/id_ed25519"),
            identityFile: "/tmp/id_ed25519"
        )
        expect(privateKeyArguments.contains("IdentityFile=none"), "key auth disables defaults")
        expect(privateKeyArguments.contains("/tmp/id_ed25519"), "key path is passed as argv")

        let authenticationData = try JSONEncoder().encode(SSHAuthentication.privateKeyContent)
        let authenticationJSON = String(decoding: authenticationData, as: UTF8.self)
        expect(!authenticationJSON.contains("PRIVATE KEY"), "authentication JSON excludes key text")

        let legacyLocationData = Data(
            #"{"ssh":{"endpoint":{"host":"example.com","user":"dev","port":2222},"remoteDirectory":"/srv/project"}}"#.utf8
        )
        let legacyLocation = try JSONDecoder().decode(ProjectLocation.self, from: legacyLocationData)
        expect(
            legacyLocation == .ssh(endpoint: endpoint, remoteDirectory: "/srv/project"),
            "legacy SSH location defaults to agent authentication"
        )

        let credentialID = UUID()
        let credentialStore = SSHCredentialStore(
            service: "sh.zshell.remote-ssh-tests.\(UUID().uuidString)"
        )
        defer { credentialStore.remove(credentialID) }
        try credentialStore.save("test-password", for: credentialID)
        let material = try passwordAuthentication.makeMaterial(
            credentialID: credentialID,
            credentialStore: credentialStore
        )
        guard let material else { preconditionFailure("password material missing") }
        let temporaryDirectory = material.temporaryDirectoryURL
        let passwordFile = temporaryDirectory.appendingPathComponent("password")
        let askpassFile = temporaryDirectory.appendingPathComponent("askpass")
        let passwordPermissions =
            try FileManager.default.attributesOfItem(
                atPath: passwordFile.path
            )[.posixPermissions] as? NSNumber
        let askpassPermissions =
            try FileManager.default.attributesOfItem(
                atPath: askpassFile.path
            )[.posixPermissions] as? NSNumber
        expect(passwordPermissions?.intValue == 0o600, "password material is private")
        expect(askpassPermissions?.intValue == 0o700, "askpass script is executable and private")
        expect(material.environment["SSH_ASKPASS"] == askpassFile.path, "askpass path is exported")
        material.cleanup()
        expect(!FileManager.default.fileExists(atPath: temporaryDirectory.path), "material is cleaned up")

        expect(SSHEndpoint.shellWord("~") == "~", "bare tilde")
        expect(SSHEndpoint.shellWord("~/my repo") == "~/'my repo'", "tilde home")
        expect(SSHEndpoint.shellWord("~alice/x y") == "~alice/'x y'", "tilde user")
        expect(SSHEndpoint.shellWord("~alice") == "~alice", "bare named-user tilde")
        expect(SSHEndpoint.shellWord("~alice;false") == "'~alice;false'", "named-user tilde rejects shell syntax")
        expect(SSHEndpoint.shellWord("~we ird/x") == "'~we ird/x'", "odd tilde user quoted")
        expect(SSHEndpoint.shellWord("plain path") == "'plain path'", "plain path quoted")

        let gitCommand = try endpoint.transportArguments(
            connectTimeout: 5,
            command: ["/usr/bin/git", "-C", "~/repo", "status"]
        )
        expect(
            gitCommand.last?.contains("~/'repo'") == true,
            "git -C keeps tilde expansion"
        )

        let configuration = FileManager.default.temporaryDirectory.appendingPathComponent("zshell-ssh-config-\(UUID().uuidString)")
        try Data("Host test-host\n    HostName example.com\n".utf8).write(to: configuration)
        defer { try? FileManager.default.removeItem(at: configuration) }
        let configurationArguments = try SSHEndpoint.configurationArguments(environment: ["ZSHELL_SSH_CONFIG_FILE": configuration.path])
        expect(configurationArguments == ["-F", configuration.path], "an independent SSH configuration is passed as argv")
        let defaultConfiguration = try SSHEndpoint.configurationArguments(environment: [:])
        expect(defaultConfiguration.isEmpty, "ordinary SSH uses its existing configuration")
        for path in [
            "relative/config", configuration.path + "\n", configuration.path + ".missing", configuration.deletingLastPathComponent().path,
        ] {
            do {
                _ = try SSHEndpoint.configurationArguments(environment: ["ZSHELL_SSH_CONFIG_FILE": path])
                preconditionFailure("invalid SSH configuration accepted")
            } catch { passed += 1 }
        }

        let listing = SSHEndpoint.parseDirectoryListing("src/\nREADME.md\n.git/\n\nsub dir/\n")
        expect(
            listing == [
                SSHEndpoint.DirectoryEntry(name: "src", isDirectory: true),
                SSHEndpoint.DirectoryEntry(name: "README.md", isDirectory: false),
                SSHEndpoint.DirectoryEntry(name: "sub dir", isDirectory: true),
            ],
            "listing parse marks directories and hides .git"
        )

        for invalid in [
            "", "-proxy", "bad host", "example.com\u{0000}", "example\n.com", "example.com\u{001b}", "example.com\u{007f}",
        ] {
            do {
                _ = try SSHEndpoint(host: invalid)
                preconditionFailure("invalid host accepted")
            } catch {
                passed += 1
            }
        }
        for invalidUser in [
            "bad user", "bad@user", "-oProxyCommand=id;#", "-root", "dev\u{0000}", "dev\nname", "dev\u{001b}",
        ] {
            do {
                _ = try SSHEndpoint(host: "example.com", user: invalidUser)
                preconditionFailure("invalid user accepted: \(invalidUser.debugDescription)")
            } catch {
                passed += 1
            }
        }
        for invalidJSON in [
            #"{"host":"-oProxyCommand=id"}"#,
            #"{"host":"example.com","user":"-oProxyCommand=id;#"}"#,
            #"{"host":"example\u0007.com"}"#,
            #"{"host":"example.com","user":"dev\u0000"}"#,
            #"{"host":"example.com","port":65536}"#,
            #"{"host":""}"#,
        ] {
            do {
                _ = try JSONDecoder().decode(SSHEndpoint.self, from: Data(invalidJSON.utf8))
                preconditionFailure("invalid endpoint JSON accepted: \(invalidJSON)")
            } catch {
                passed += 1
            }
        }
        do {
            _ = try SSHEndpoint(host: "example.com", port: 65_536)
            preconditionFailure("invalid port accepted")
        } catch {
            passed += 1
        }

        // Verify OpenSSHDynamicForward passes "--" before destination for master, -O check, and -O forward.
        let fakeSSHDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-fake-ssh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeSSHDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeSSHDir) }
        let argvLog = fakeSSHDir.appendingPathComponent("argv.log")
        let fakeSSH = fakeSSHDir.appendingPathComponent("ssh")
        let script = """
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(argvLog.path)"
            control=""
            prev=""
            for arg in "$@"; do
              if [ "$prev" = "-S" ]; then control="$arg"; fi
              prev="$arg"
            done
            case " $* " in
              *" -O check "*) exit 0 ;;
              *" -O forward "*) exit 0 ;;
              *" -N "*)
                : > "$control"
                exec /bin/sleep 5
                ;;
            esac
            exit 1
            """
        try Data(script.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSSH.path)
        let forwardTransport = OpenSSHTransport(executableURL: fakeSSH, timeout: 2)
        let forward = try forwardTransport.startDynamicForwarding(endpoint: endpoint)
        forward.close()
        let loggedCalls = try String(contentsOf: argvLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        expect(
            loggedCalls.contains { $0.hasSuffix("-N -- dev@example.com") },
            "dynamic forward master separates options from destination"
        )
        expect(
            loggedCalls.contains { $0.hasSuffix("-O check -- dev@example.com") },
            "dynamic forward check separates options from destination"
        )
        expect(
            loggedCalls.contains { $0.contains("-O forward -D 127.0.0.1:") && $0.hasSuffix(" -- dev@example.com") },
            "dynamic forward bind separates options from destination"
        )

        let roundTrip = try JSONDecoder().decode(
            ProjectLocation.self,
            from: JSONEncoder().encode(
                ProjectLocation.ssh(endpoint: endpoint, remoteDirectory: "/srv/project")
            )
        )
        expect(
            roundTrip == .ssh(endpoint: endpoint, remoteDirectory: "/srv/project"),
            "location Codable round trip"
        )

        let bounded = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '123456'; printf 'abcdef' >&2"],
            timeout: 1,
            outputLimit: 7
        )
        expect(!bounded.timedOut, "bounded process completes")
        expect(bounded.output.wasTruncated, "combined output limit reported")
        expect(
            bounded.output.stdout.utf8.count + bounded.output.stderr.utf8.count == 7,
            "combined output is bounded"
        )

        let timedOut = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 5"],
            timeout: 0.05,
            outputLimit: 32
        )
        expect(timedOut.timedOut, "process timeout")

        let input = Data((0 ..< 190_000).map { UInt8($0 % 251) })
        let inputRoundTrip = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/base64"),
            arguments: [], timeout: 3, outputLimit: 512_000, standardInput: input
        )
        expect(inputRoundTrip.terminationStatus == 0 && !inputRoundTrip.timedOut, "bounded stdin completes")
        expect(
            Data(base64Encoded: inputRoundTrip.output.stdout, options: .ignoreUnknownCharacters) == input,
            "bounded stdin preserves binary data")
        let inputTimedOut = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 2"],
            timeout: 0.1, outputLimit: 32, standardInput: Data(repeating: 65, count: 1024 * 1024)
        )
        expect(inputTimedOut.timedOut, "stdin backpressure does not outlive the process timeout")

        for standardInput: Data? in [nil, Data(repeating: 65, count: 1024 * 1024)] {
            let ready = FileManager.default.temporaryDirectory
                .appendingPathComponent("zshell-cancellation-ready-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: ready) }
            let finished = DispatchSemaphore(value: 0)
            let task = Task.detached {
                do {
                    _ = try BoundedProcessRunner.run(
                        executableURL: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", #": > "$1" && exec /bin/sleep 5"#, "zshell-cancellation-test", ready.path],
                        timeout: 3, outputLimit: 32, standardInput: standardInput
                    )
                    preconditionFailure("cancelled process returned a normal result")
                } catch is CancellationError { finished.signal() } catch { preconditionFailure("cancelled process returned \(error)") }
            }
            let readyDeadline = DispatchTime.now() + 2
            while !FileManager.default.fileExists(atPath: ready.path), DispatchTime.now() < readyDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: ready.path) else {
                task.cancel()
                _ = finished.wait(timeout: .now() + 1)
                throw NSError(
                    domain: "RemoteSSHTests", code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Cancellation test process did not become ready."
                    ])
            }
            task.cancel()
            expect(
                finished.wait(timeout: .now() + 1) == .success,
                "cancellation stops a process promptly with and without stdin")
        }
        let exitDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-cancelled-exit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exitDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exitDirectory) }
        let exitReady = exitDirectory.appendingPathComponent("ready")
        let exitRelease = exitDirectory.appendingPathComponent("release")
        let exitFinished = DispatchSemaphore(value: 0)
        let exitTask = Task.detached {
            do {
                _ = try BoundedProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: [
                        "-c", #": > "$1"; while [ ! -f "$2" ]; do :; done"#,
                        "zshell-cancelled-exit", exitReady.path, exitRelease.path,
                    ],
                    timeout: 3, outputLimit: 32
                )
                preconditionFailure("process completion swallowed cancellation")
            } catch is CancellationError { exitFinished.signal() } catch { preconditionFailure("cancelled process exit returned \(error)") }
        }
        let exitDeadline = DispatchTime.now() + 2
        while !FileManager.default.fileExists(atPath: exitReady.path), DispatchTime.now() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        guard FileManager.default.fileExists(atPath: exitReady.path) else {
            exitTask.cancel()
            _ = exitFinished.wait(timeout: .now() + 1)
            throw NSError(
                domain: "RemoteSSHTests", code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Cancellation exit test process did not become ready."
                ])
        }
        exitTask.cancel()
        try Data().write(to: exitRelease)
        expect(
            exitFinished.wait(timeout: .now() + 1) == .success,
            "process exit during a wait does not swallow cancellation")
        let cancelledBeforeLaunch = DispatchSemaphore(value: 0)
        let cancelledTask = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            do {
                _ = try BoundedProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/missing-cancelled-process"), arguments: [],
                    timeout: 3, outputLimit: 32
                )
                preconditionFailure("pre-cancelled task launched a process")
            } catch is CancellationError { cancelledBeforeLaunch.signal() } catch {
                preconditionFailure("pre-cancelled task attempted launch: \(error)")
            }
        }
        cancelledTask.cancel()
        expect(cancelledBeforeLaunch.wait(timeout: .now() + 1) == .success, "pre-cancelled work never launches a process")

        let cleanupFinished = DispatchSemaphore(value: 0)
        let cleanupTimedOut = DispatchSemaphore(value: 0)
        let cleanupTask = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            do {
                let result = try BoundedProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf cleanup"],
                    timeout: 1, outputLimit: 32, cancellable: false
                )
                precondition(
                    result.terminationStatus == 0 && result.output.stdout == "cleanup" && !result.timedOut,
                    "pre-cancelled cleanup did not run")
                cleanupFinished.signal()
                let timedOut = try BoundedProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"],
                    timeout: 0.05, outputLimit: 32, cancellable: false
                )
                precondition(timedOut.timedOut, "cleanup ignored its timeout")
                cleanupTimedOut.signal()
            } catch { preconditionFailure("cancelled cleanup returned \(error)") }
        }
        cleanupTask.cancel()
        expect(cleanupFinished.wait(timeout: .now() + 1) == .success, "pre-cancelled cleanup still launches a process")
        expect(cleanupTimedOut.wait(timeout: .now() + 1) == .success, "cleanup in a cancelled task remains timeout-bounded")

        let detachedTTY = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec < /dev/tty"],
            timeout: 1,
            outputLimit: 128
        )
        expect(!detachedTTY.timedOut && detachedTTY.terminationStatus != 0, "child is detached from controlling TTY")

        let emptyZdotdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-empty-zdotdir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyZdotdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyZdotdir) }
        let interactiveShell = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-l", "-i", "-c", "printf ok"],
            timeout: 3,
            outputLimit: 128,
            environment: ["HOME": emptyZdotdir.path, "ZDOTDIR": emptyZdotdir.path, "PATH": "/usr/bin:/bin"]
        )
        expect(
            !interactiveShell.timedOut && interactiveShell.terminationStatus == 0 && interactiveShell.output.stdout == "ok",
            "interactive login shell completes without SIGTTIN"
        )

        let grandchildStarted = Date()
        let grandchildResult = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"/bin/sleep 30 & printf "%s" "$!"; wait"#],
            timeout: 0.15,
            outputLimit: 128
        )
        let grandchildElapsed = Date().timeIntervalSince(grandchildStarted)
        expect(grandchildResult.timedOut && grandchildElapsed < 2, "timeout stops a shell with a grandchild holding stdout")
        let grandchildPID = Int32(grandchildResult.output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        expect(grandchildPID > 1, "grandchild PID reported before timeout")
        let grandchildDeadline = DispatchTime.now() + 0.5
        while Darwin.kill(grandchildPID, 0) == 0, DispatchTime.now() < grandchildDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        expect(Darwin.kill(grandchildPID, 0) != 0, "timeout terminates grandchild holding inherited pipes")

        print("Remote SSH tests: \(passed) passed, 0 failed")
    }
}
