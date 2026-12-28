import AppKit
import Foundation
import WebKit
@testable import zshell

@main
struct BrowserRemoteRoutingTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var complete = false
        var failure: Error?
        Task { @MainActor in
            do { try await verify() } catch { failure = error }
            complete = true
        }
        let deadline = Date().addingTimeInterval(110)
        while !complete && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        if let failure { fputs("Remote browser test failed: \(failure)\n", stderr); exit(1) }
        guard complete else { fputs("Remote browser test timed out.\n", stderr); exit(1) }
    }

    @MainActor private static func verify() async throws {
        let arguments = CommandLine.arguments
        let backend = arguments[1]
        let sshPort = Int(arguments[2])!
        let primaryPort = Int(arguments[3])!
        let secondaryPort = Int(arguments[4])!
        let dualPort = Int(arguments[5])!
        guard BrowserRemoteRouting.routedURL(URL(string: "http://127.0.0.2:3000/a")!).host == "127-0-0-2.zshell-remote.localhost",
            BrowserRemoteRouting.loopbackTarget(forAlias: "127-0-0-2.zshell-remote.localhost") == "127.0.0.2",
            BrowserRemoteRouting.displayURL(URL(string: "http://ipv6-1.zshell-remote.localhost:3000/a")!).absoluteString
                == "http://[::1]:3000/a",
            BrowserRemoteRouting.isLoopback(URL(string: "http://[::]:3000/a")!),
            BrowserRemoteRouting.routedURL(URL(string: "http://[::]:3000/a")!).host == BrowserRemoteRouting.aliasHost,
            BrowserRemoteRouting.loopbackTarget(forAlias: "8-8-8-8.zshell-remote.localhost") == nil
        else {
            throw failure("Routing lost the requested loopback address")
        }
        let equivalentLoopbackCases: [(String, String)] = [
            ("http://[::ffff:127.0.0.1]:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://[::ffff:7f00:1]:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://[0:0:0:0:0:ffff:127.0.0.1]:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://[::ffff:0.0.0.0]:3000/a", "http://zshell-remote.localhost:3000/a"),
            ("http://[::ffff:0:0]:3000/a", "http://zshell-remote.localhost:3000/a"),
            ("http://[0:0:0:0:0:0:0:1]:3000/a", "http://ipv6-1.zshell-remote.localhost:3000/a"),
            ("http://[0::1]:3000/a", "http://ipv6-1.zshell-remote.localhost:3000/a"),
            ("http://[0:0:0:0:0:0:0:0]:3000/a", "http://zshell-remote.localhost:3000/a"),
            ("http://[::1%25lo0]:3000/a", "http://ipv6-1.zshell-remote.localhost:3000/a"),
            ("http://2130706433:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://0x7f000001:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://0x7f.0.0.1:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://0177.1:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://0177.0.0.1:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://017700000001:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://0:3000/a", "http://zshell-remote.localhost:3000/a"),
            ("http://0x0:3000/a", "http://zshell-remote.localhost:3000/a"),
            ("http://127.1:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://127.0.1:3000/a", "http://127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://x@127.0.0.1:3000/a", "http://x@127-0-0-1.zshell-remote.localhost:3000/a"),
            ("http://x@[::1]:3000/a", "http://x@ipv6-1.zshell-remote.localhost:3000/a"),
            ("http://x@localhost.:3000/a", "http://x@zshell-remote.localhost:3000/a"),
            ("http://user:pass@2130706433:3000/a", "http://user:pass@127-0-0-1.zshell-remote.localhost:3000/a"),
        ]
        for (raw, expected) in equivalentLoopbackCases {
            guard let url = URL(string: raw),
                BrowserRemoteRouting.isDirectLoopback(url),
                BrowserRemoteRouting.isLoopback(url),
                BrowserRemoteRouting.routedURL(url).absoluteString == expected
            else {
                throw failure("Equivalent loopback URL was not routed cleanly: \(raw) -> \(expected)")
            }
        }
        for nonLoopback in [
            "http://example.com:3000/a",
            "http://localhost.example.com:3000/a",
            "http://0.1.2.3:3000/a",
            "http://8.8.8.8:3000/a",
            "http://[::ffff:10.0.0.1]:3000/a",
            "http://[2001:db8::1]:3000/a",
            "http://[fe80::1%25en0]:3000/a",
            "http://zshell-remote.localhost:3000/a",
        ] {
            guard let url = URL(string: nonLoopback),
                !BrowserRemoteRouting.isDirectLoopback(url),
                BrowserRemoteRouting.routedURL(url) == url
            else {
                throw failure("Non-loopback URL was misclassified as direct loopback: \(nonLoopback)")
            }
        }
        AppSettings.shared.preserveTerminalSessions = false
        AppSettings.shared.restoreTerminalHistory = false
        AppSettings.shared.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        let manager = TerminalManager()
        defer { manager.projects.forEach { $0.terminateAll() } }
        let localProject = manager.projects[0]
        let endpoint = try SSHEndpoint(host: "127.0.0.1", port: sshPort)
        manager.newSSHProject(endpoint: endpoint, remoteDirectory: nil)
        guard let project = manager.projects.first(where: { $0.isRemote }),
            let caller = project.sessions.first
        else { throw failure("SSH project or terminal missing") }

        let response = await request(
            "browser.open", caller: caller.id,
            params: [
                "url": .string("http://localhost:\(primaryPort)/redirect?start=1#before"),
                "tab": .bool(true), "focus": .bool(false),
            ])
        guard response.ok, let id = response.result?.objectValue?["browser_id"]?.stringValue,
            let browser = project.tabs.flatMap(\.browsers).first(where: { $0.id.uuidString == id }),
            let routing = browser.remoteRouting
        else { throw failure("Automation did not create a project-bound remote browser: \(String(describing: response.error))") }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = browser.webView
        defer { window.contentView = nil; window.close() }
        try await waitForPage(browser, expectedPath: "/page/next")
        let deadline = Date().addingTimeInterval(10)
        var values: [String: Any] = [:]
        repeat {
            values =
                try await browser.webView.evaluateJavaScript(
                    "({state:window.fixtureState,script:window.fixtureScript,dynamic:window.fixtureDynamic,pixel:document.querySelector('#pixel').complete && document.querySelector('#pixel').naturalWidth > 0,frame:!!document.querySelector('#child').contentWindow})"
                ) as? [String: Any] ?? [:]
            if let state = values["state"] as? [String: Any],
                state["websocket"] as? String == "hmr-echo", state["api"] != nil,
                values["script"] as? String == "loaded", values["dynamic"] as? String == "loaded",
                values["pixel"] as? Bool == true
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        } while Date() < deadline
        guard let state = values["state"] as? [String: Any],
            state["path"] as? String == "/page/next",
            state["query"] as? String == "?from=redirect&encoded=%2F",
            state["hash"] as? String == "#fragment",
            state["websocket"] as? String == "hmr-echo",
            let api = state["api"] as? [String: Any], api["server"] as? String == "primary",
            values["script"] as? String == "loaded", values["dynamic"] as? String == "loaded",
            values["pixel"] as? Bool == true, values["frame"] as? Bool == true
        else {
            throw failure("Redirect, resources, fetch or WebSocket did not load: \(values)")
        }
        guard browser.webView.url?.port == secondaryPort, routing.localProxyPort != nil,
            browser.urlString == "http://localhost:\(secondaryPort)/page/next?from=redirect&encoded=%2F#fragment",
            browser.snapshotURL == browser.urlString
        else {
            throw failure("The browser lost the original remote URL or did not establish SSH forwarding")
        }
        let faviconDeadline = Date().addingTimeInterval(10)
        while browser.favicon == nil, Date() < faviconDeadline { try await Task.sleep(for: .milliseconds(50)) }
        guard browser.favicon != nil else { throw failure("The redirected remote favicon did not load") }
        let faviconEquivalentURLs = [
            "http://[::ffff:127.0.0.1]:\(primaryPort)/favicon-equiv-mapped-v4-\(backend).png",
            "http://[::ffff:0.0.0.0]:\(primaryPort)/favicon-equiv-mapped-zero-\(backend).png",
            "http://[0:0:0:0:0:0:0:1]:\(dualPort)/favicon-equiv-expanded-v6-\(backend).png",
            "http://[0::1]:\(dualPort)/favicon-equiv-zero-v6-\(backend).png",
            "http://[0:0:0:0:0:0:0:0]:\(primaryPort)/favicon-equiv-unspec-v6-\(backend).png",
            "http://[::1%25lo0]:\(dualPort)/favicon-equiv-zone-v6-\(backend).png",
            "http://2130706433:\(primaryPort)/favicon-equiv-dec-v4-\(backend).png",
            "http://0x7f000001:\(primaryPort)/favicon-equiv-hex-v4-\(backend).png",
            "http://0x7f.0.0.1:\(primaryPort)/favicon-equiv-hex-dot-v4-\(backend).png",
            "http://0177.1:\(primaryPort)/favicon-equiv-oct-short-v4-\(backend).png",
            "http://0177.0.0.1:\(primaryPort)/favicon-equiv-oct-v4-\(backend).png",
            "http://0:\(primaryPort)/favicon-equiv-zero-\(backend).png",
            "http://0x0:\(primaryPort)/favicon-equiv-hex-zero-\(backend).png",
            "http://127.1:\(primaryPort)/favicon-equiv-short-127-\(backend).png",
            "http://x@127.0.0.1:\(primaryPort)/favicon-equiv-userinfo-v4-\(backend).png",
            "http://x@[::1]:\(dualPort)/favicon-equiv-userinfo-v6-\(backend).png",
            "http://x@localhost.:\(primaryPort)/favicon-equiv-userinfo-localhost-\(backend).png",
        ]
        for raw in faviconEquivalentURLs {
            let url = URL(string: raw)!
            let (_, response) = try await routing.faviconData(for: URLRequest(url: url))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw failure("Equivalent loopback favicon did not route cleanly: \(raw)")
            }
        }
        let waited = await request("browser.wait", caller: caller.id, params: ["browser_id": .string(id), "timeout_ms": .number(10_000)])
        guard waited.ok else { throw failure("Automation wait failed: \(String(describing: waited.error))") }
        _ = try await browser.webView.evaluateJavaScript(
            "document.cookie='remote_scope=only; path=/'; localStorage.setItem('remote_scope','only'); true")

        let second = project.newBrowserTab(initialURL: "http://localhost:\(secondaryPort)/page/second", initialFocus: .none, focus: false)
        try await waitForPage(second, expectedPath: "/page/second")
        guard second.remoteRouting === routing,
            try await second.webView.evaluateJavaScript("document.cookie.includes('remote_scope=only')") as? Bool == true
        else {
            throw failure("Browsers in one remote project did not share their routing and site data")
        }
        // Non-main-frame direct loopback navigations must cancel on normal (non-automation-restricted) tabs too.
        guard !second.automation.restrictsNavigation else {
            throw failure("Expected normal browser tab without automation navigation restriction")
        }
        for raw in [
            "http://127.0.0.1:\(primaryPort)/subframe-blocked-\(backend)",
            "http://x@127.0.0.1:\(primaryPort)/subframe-userinfo-v4-\(backend)",
            "http://x@[::1]:\(dualPort)/subframe-userinfo-v6-\(backend)",
            "http://2130706433:\(primaryPort)/subframe-dec-v4-\(backend)",
        ] {
            let policy = await navigationPolicy(second, url: URL(string: raw)!)
            guard policy == .cancel else {
                throw failure("Non-main-frame direct loopback navigation was allowed: \(raw)")
            }
        }
        let routedSubframe = URL(string: "http://zshell-remote.localhost:\(primaryPort)/subframe-allowed-\(backend)")!
        guard await navigationPolicy(second, url: routedSubframe) == .allow else {
            throw failure("Routed non-main-frame alias navigation was unexpectedly blocked")
        }
        let local = localProject.newBrowserTab(
            initialURL: "http://localhost:\(secondaryPort)/page/local", initialFocus: .none, focus: false)
        try await waitForPage(local, expectedPath: "/page/local")
        guard local.remoteRouting == nil,
            try await local.webView.evaluateJavaScript("document.cookie.includes('remote_scope=only')") as? Bool == false
        else {
            throw failure("Local and remote browser data stores were not isolated")
        }
        manager.newSSHProject(endpoint: endpoint, remoteDirectory: nil)
        guard let otherProject = manager.projects.first(where: { $0.isRemote && $0 !== project }) else {
            throw failure("Second remote project missing")
        }
        let other = otherProject.newBrowserTab(
            initialURL: "http://localhost:\(secondaryPort)/page/other", initialFocus: .none, focus: false)
        try await waitForPage(other, expectedPath: "/page/other")
        guard other.remoteRouting !== routing,
            try await other.webView.evaluateJavaScript("document.cookie.includes('remote_scope=only')") as? Bool == false
        else {
            throw failure("Separate remote projects shared site data")
        }

        for (host, label) in [("127.0.0.1", "loopback4"), ("[::1]", "loopback6")] {
            other.navigate(to: "http://\(host):\(dualPort)/api?address")
            try await waitForPage(other, expectedPath: "/api")
            let body = try await other.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
            guard body.contains("\"server\": \"\(label)\""), other.urlString == "http://\(host):\(dualPort)/api?address" else {
                throw failure("http://\(host) reached the wrong remote loopback service: \(body) \(other.urlString)")
            }
        }
        other.navigate(to: "http://[::]:\(primaryPort)/api?wildcard=\(backend)")
        try await waitForPage(other, expectedPath: "/api")
        let wildcardBody = try await other.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
        guard wildcardBody.contains("\"server\": \"primary\""),
            other.webView.url?.host == BrowserRemoteRouting.aliasHost,
            other.urlString == "http://localhost:\(primaryPort)/api?wildcard=\(backend)"
        else {
            throw failure("IPv6 wildcard navigation bypassed the remote localhost route: \(wildcardBody)")
        }

        guard let secondTab = project.tabs.first(where: { $0.browsers.contains { $0 === second } }),
            manager.moveTab(id: secondTab.id, from: project.id, to: otherProject.id, in: ObjectIdentifier(manager)).failure == nil
        else {
            throw failure("Moving the remote browser tab failed")
        }
        try await waitForPage(second, expectedPath: "/page/second")
        guard second.remoteRouting === other.remoteRouting,
            try await second.webView.evaluateJavaScript("document.cookie.includes('remote_scope=only')") as? Bool == false
        else {
            throw failure("Moved remote browser kept the source project's routing or site data")
        }

        // A fresh remote project's first, public document must already block
        // direct loopback loads the bridge does not rewrite.
        manager.newSSHProject(endpoint: endpoint, remoteDirectory: nil)
        guard let freshProject = manager.projects.last(where: { $0.isRemote && $0 !== project && $0 !== otherProject }) else {
            throw failure("Third remote project missing")
        }
        let fresh = freshProject.newBrowserTab(initialURL: nil, initialFocus: .none, focus: false)
        guard fresh.remoteRouting?.loopbackRules == nil else { throw failure("Fresh routing already had rules") }
        fresh.navigate(
            to:
                "data:text/html,<img srcset='http://127.0.0.1:\(primaryPort)/srcset-\(backend) 1x'><img srcset='http://[::]:\(dualPort)/srcset-ipv6-\(backend) 1x'><img srcset='http://x@127.0.0.1:\(primaryPort)/srcset-userinfo-v4-\(backend) 1x'><img srcset='http://x@[::1]:\(dualPort)/srcset-userinfo-v6-\(backend) 1x'><img srcset='http://x@localhost.:\(primaryPort)/srcset-userinfo-localhost-\(backend) 1x'><img srcset='http://[0:0:0:0:0:0:0:1]:\(dualPort)/srcset-expanded-v6-\(backend) 1x'><img srcset='http://[0::1]:\(dualPort)/srcset-zero-v6-\(backend) 1x'><img srcset='http://[0:0:0:0:0:0:0:0]:\(primaryPort)/srcset-unspec-v6-\(backend) 1x'><img srcset='http://[::ffff:127.0.0.1]:\(primaryPort)/srcset-mapped-v4-\(backend) 1x'><img srcset='http://[::ffff:0.0.0.0]:\(primaryPort)/srcset-mapped-zero-\(backend) 1x'><img srcset='http://2130706433:\(primaryPort)/srcset-dec-v4-\(backend) 1x'><img srcset='http://0x7f000001:\(primaryPort)/srcset-hex-v4-\(backend) 1x'><img srcset='http://0x7f.0.0.1:\(primaryPort)/srcset-hex-dot-v4-\(backend) 1x'><img srcset='http://0177.1:\(primaryPort)/srcset-oct-short-v4-\(backend) 1x'><img srcset='http://0177.0.0.1:\(primaryPort)/srcset-oct-v4-\(backend) 1x'><img srcset='http://0:\(primaryPort)/srcset-zero-\(backend) 1x'><img srcset='http://0x0:\(primaryPort)/srcset-hex-zero-\(backend) 1x'><img srcset='http://127.1:\(primaryPort)/srcset-short-127-\(backend) 1x'>"
        )
        let freshDeadline = Date().addingTimeInterval(5)
        while fresh.webView.url?.scheme != "data" || fresh.navigationIsLoading, Date() < freshDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(500))
        guard fresh.webView.url?.scheme == "data", fresh.remoteRouting?.loopbackRules != nil,
            fresh.remoteRouting?.localProxyPort == nil
        else {
            throw failure("A public remote-project page loaded without loopback rules or started forwarding")
        }
        // Its first loopback requests start forwarding and wait for it.
        fresh.navigate(
            to:
                "data:text/html,<script>fetch('http://localhost:\(primaryPort)/api?early=\(backend)').then(r=>r.json()).then(v=>window.early=v.path);const ws=new WebSocket('ws://localhost:\(primaryPort)/socket?early=\(backend)');ws.onopen=()=>ws.send('early-echo');ws.onmessage=e=>window.earlySocket=e.data;const x=new XMLHttpRequest();x.open('GET','http://localhost:\(primaryPort)/api?early-xhr=\(backend)');x.onload=()=>window.earlyXHR=JSON.parse(x.responseText).path;x.send();const i=new Image();i.onload=()=>window.earlyImage='loaded';i.src='http://127.0.0.1:\(primaryPort)/pixel.png?early=\(backend)'</script>"
        )
        let earlyDeadline = Date().addingTimeInterval(10)
        var early: [String] = []
        while Date() < earlyDeadline {
            early =
                try await fresh.webView.evaluateJavaScript(
                    "[String(window.early), String(window.earlySocket), String(window.earlyXHR), String(window.earlyImage)]") as? [String]
                ?? []
            if early == ["/api?early=\(backend)", "early-echo", "/api?early-xhr=\(backend)", "loaded"] { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard early == ["/api?early=\(backend)", "early-echo", "/api?early-xhr=\(backend)", "loaded"],
            fresh.remoteRouting?.localProxyPort != nil
        else {
            throw failure("A public page's first loopback fetch, WebSocket, XHR or image did not reach the tunnel: \(early)")
        }
        _ = try await fresh.webView.evaluateJavaScript(
            "(()=>{fetch('http://[::]:\(primaryPort)/api?wildcard-fetch=\(backend)').then(r=>r.json()).then(v=>window.wildcardFetch=v.path);const ws=new WebSocket('ws://[::]:\(primaryPort)/socket?wildcard=\(backend)');ws.onopen=()=>ws.send('wildcard-echo');ws.onmessage=e=>window.wildcardSocket=e.data;const x=new XMLHttpRequest();x.open('GET','http://[::]:\(primaryPort)/api?wildcard-xhr=\(backend)');x.onload=()=>window.wildcardXHR=JSON.parse(x.responseText).path;x.send();const i=new Image();i.onload=()=>window.wildcardImage='loaded';i.src='http://[::]:\(primaryPort)/pixel.png?wildcard=\(backend)';return true})()"
        )
        let wildcardDeadline = Date().addingTimeInterval(10)
        var wildcard: [String] = []
        while Date() < wildcardDeadline {
            wildcard =
                try await fresh.webView.evaluateJavaScript(
                    "[String(window.wildcardFetch),String(window.wildcardSocket),String(window.wildcardXHR),String(window.wildcardImage)]")
                as? [String] ?? []
            if wildcard == ["/api?wildcard-fetch=\(backend)", "wildcard-echo", "/api?wildcard-xhr=\(backend)", "loaded"] { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard wildcard == ["/api?wildcard-fetch=\(backend)", "wildcard-echo", "/api?wildcard-xhr=\(backend)", "loaded"] else {
            throw failure("A page's IPv6 wildcard fetch, WebSocket, XHR or image bypassed routing: \(wildcard)")
        }
        let freshRouting = fresh.remoteRouting!
        let publicURL = fresh.webView.url
        _ = try await fresh.webView.evaluateJavaScript(
            "window.publicPageToken='preserved';window.routingInvalidations=0;window.addEventListener('\(BrowserRemoteRouting.loopbackInvalidationName)',()=>window.routingInvalidations++);true"
        )
        for available in [false, true] {
            freshRouting.setAvailable(available, projectID: freshProject.id)
            let deadline = Date().addingTimeInterval(5)
            let expected = available ? 2 : 1
            while Date() < deadline,
                (try await fresh.webView.evaluateJavaScript("window.routingInvalidations") as? Int ?? 0) < expected
            {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard (try await fresh.webView.evaluateJavaScript("window.routingInvalidations") as? Int ?? 0) >= expected,
                fresh.webView.url == publicURL, freshRouting.localProxyPort == nil
            else {
                throw failure("Public-page routing invalidation reloaded the document or kept stale forwarding")
            }
        }
        _ = try await fresh.webView.evaluateJavaScript(
            "(()=>{fetch('http://localhost:\(primaryPort)/api?reconnected=\(backend)').then(r=>r.json()).then(v=>window.reconnected=v.path);const ws=new WebSocket('ws://localhost:\(primaryPort)/socket?reconnected=\(backend)');ws.onopen=()=>ws.send('reconnected-echo');ws.onmessage=e=>window.reconnectedSocket=e.data;const x=new XMLHttpRequest();x.open('GET','http://localhost:\(primaryPort)/api?reconnected-xhr=\(backend)');x.onload=()=>window.reconnectedXHR=JSON.parse(x.responseText).path;x.send();const i=new Image();i.onload=()=>window.reconnectedImage='loaded';i.src='http://127.0.0.1:\(primaryPort)/pixel.png?reconnected=\(backend)';return true})()"
        )
        let reconnectedDeadline = Date().addingTimeInterval(10)
        var reconnected: [String] = []
        repeat {
            reconnected =
                try await fresh.webView.evaluateJavaScript(
                    "[String(window.reconnected),String(window.reconnectedSocket),String(window.reconnectedXHR),String(window.reconnectedImage),window.publicPageToken]"
                ) as? [String] ?? []
            if reconnected == ["/api?reconnected=\(backend)", "reconnected-echo", "/api?reconnected-xhr=\(backend)", "loaded", "preserved"]
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        } while Date() < reconnectedDeadline
        guard reconnected == ["/api?reconnected=\(backend)", "reconnected-echo", "/api?reconnected-xhr=\(backend)", "loaded", "preserved"],
            fresh.webView.url == publicURL, freshRouting.localProxyPort != nil
        else {
            throw failure("Public-page loopback requests did not reconnect without reloading: \(reconnected)")
        }
        fresh.close()

        other.remoteRouting!.setAvailable(false, projectID: otherProject.id)
        other.navigate(to: "data:text/html,<title>public</title><p>public</p>")
        let publicDeadline = Date().addingTimeInterval(5)
        while other.webView.url?.scheme != "data" || other.webView.isLoading, Date() < publicDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(300))
        guard other.webView.url?.scheme == "data", other.errorMessage == nil, !other.isPreparingNavigation,
            other.remoteRouting?.localProxyPort == nil
        else {
            throw failure("A public page waited for or failed on remote forwarding")
        }

        let oldPort = routing.localProxyPort!
        routing.setAvailable(false, projectID: project.id)
        _ = try? await browser.webView.evaluateJavaScript(
            "(()=>{fetch('http://localhost:\(primaryPort)/blocked-fetch-\(backend)').catch(()=>{});new WebSocket('ws://localhost:\(primaryPort)/socket?blocked=\(backend)');fetch('http://[::]:\(dualPort)/blocked-ipv6-fetch-\(backend)').catch(()=>{});new WebSocket('ws://[::]:\(dualPort)/socket?blocked-ipv6=\(backend)');return true})()"
        )
        try await Task.sleep(for: .milliseconds(500))
        browser.navigate(to: "http://localhost:\(primaryPort)/must-not-reach-local-\(backend)")
        try await Task.sleep(for: .milliseconds(500))
        guard routing.localProxyPort == nil, browser.errorMessage != nil else {
            throw failure("Disconnected remote browser did not fail closed")
        }
        routing.setAvailable(true, projectID: project.id)
        let reconnectDeadline = Date().addingTimeInterval(5)
        while browser.errorMessage != nil, Date() < reconnectDeadline { try await Task.sleep(for: .milliseconds(20)) }
        try await waitForPage(browser, expectedPath: "/must-not-reach-local-\(backend)")
        guard routing.localProxyPort != nil else { throw failure("Remote browser did not reconnect") }
        second.close()
        browser.close()
        try await Task.sleep(for: .milliseconds(300))
        guard routing.localProxyPort == nil else { throw failure("Closing the last remote browser did not release forwarding") }
        print(
            "PASS \(backend): SSH project/browser automation, redirect, original URL, HTTP resources, fetch, WebSocket, project isolation and reconnect (old proxy \(oldPort))"
        )
    }

    @MainActor private static func waitForPage(_ browser: BrowserTab, expectedPath: String) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let message = browser.errorMessage { throw failure("Navigation failed: \(message)") }
            if !browser.navigationIsLoading, browser.webView.url?.path == expectedPath,
                (try? await browser.webView.evaluateJavaScript("document.readyState")) as? String == "complete"
            {
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw failure("Timed out loading \(expectedPath), current URL \(String(describing: browser.webView.url))")
    }

    @MainActor private static func request(_ method: String, caller: UUID, params: [String: ZshellJSONValue]) async
        -> ZshellAutomationResponse
    {
        await ZshellAutomationRouter.route(
            ZshellAutomationRequest(
                version: 1, id: UUID().uuidString, method: method,
                token: "fixture-only", terminalID: caller.uuidString, params: params),
            callerTerminalID: caller
        )
    }

    private final class SubframeNavigationAction: WKNavigationAction {
        private let actionRequest: URLRequest
        init(url: URL) {
            actionRequest = URLRequest(url: url)
            super.init()
        }
        override var request: URLRequest { actionRequest }
        override var targetFrame: WKFrameInfo? { nil }
    }

    @MainActor private static func navigationPolicy(_ browser: BrowserTab, url: URL) async -> WKNavigationActionPolicy {
        await withCheckedContinuation { continuation in
            browser.webView(browser.webView, decidePolicyFor: SubframeNavigationAction(url: url)) { policy in
                continuation.resume(returning: policy)
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "BrowserRemoteRoutingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
