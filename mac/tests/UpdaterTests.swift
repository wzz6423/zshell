import AppKit
import Foundation
import Sparkle

@main
struct UpdaterTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        Task {
            do {
                if ProcessInfo.processInfo.environment["ZSHELL_DEBUG_UPDATE_NOTICE"] == "1" {
                    let updater = Updater.shared
                    precondition(updater.consumeUpdateNotice(), "The notice preview queues a post-upgrade notice")
                    precondition(!updater.consumeUpdateNotice(), "Only one workspace can claim the notice")
                    precondition(!updater.canCheckForUpdates && !updater.isPreviewingUpdate, "The notice does not enable update checks")
                    precondition(
                        UserDefaults.standard.object(forKey: "zshell.lastLaunchedBuild") == nil, "Preview preserves upgrade history")
                    print("Update notice preview test passed")
                } else if ProcessInfo.processInfo.environment["ZSHELL_DEBUG_UPDATE_PREVIEW"] == "1" {
                    try await runUpdatePreviewTest()
                } else {
                    try await runTests()
                }
                exit(0)
            } catch {
                print("Updater tests failed: \(error)")
                exit(1)
            }
        }
        application.run()
    }

    @MainActor static func runUpdatePreviewTest() async throws {
        let updater = Updater.shared
        precondition(!updater.consumeUpdateNotice(), "Simulated downloads do not announce an installation at launch")
        precondition(
            updater.isPreviewingUpdate && updater.canCheckForUpdates && updater.canPerformUpdateAction,
            "Preview enables the check button")

        updater.performUpdateAction()
        precondition(updater.phase == .checking && updater.canCancelUpdate, "Preview check is cancellable")
        updater.cancelUpdate()
        precondition(updater.phase == .idle && updater.canPerformUpdateAction, "Canceling a check releases the button")

        updater.performUpdateAction()
        try await waitUntil { updater.phase == .available }
        let previewVersion = updater.availableUpdateVersion
        precondition(previewVersion != nil && updater.canPerformUpdateAction, "Preview exposes a downloadable update")

        updater.performUpdateAction()
        try await waitUntil { (updater.downloadProgress ?? 0) > 0 }
        precondition(updater.phase == .downloading && updater.canCancelUpdate, "Preview shows cancellable download progress")
        updater.cancelUpdate()
        precondition(updater.phase == .idle && updater.availableUpdateVersion == nil, "Canceling a download clears the preview version")

        updater.performUpdateAction()
        try await waitUntil { updater.phase == .available }
        updater.performUpdateAction()
        try await waitUntil { updater.phase == .extracting }
        precondition(updater.availableUpdateVersion == previewVersion, "Preview preserves the timeline version through extraction")
        try await waitUntil { updater.phase == .readyToInstall }
        precondition(updater.canPerformUpdateAction, "Preview exposes the install action")
        updater.performUpdateAction()
        precondition(updater.phase == .installing, "Preview shows installation in progress")
        try await waitUntil { updater.phase == .upToDate }
        precondition(updater.availableUpdateVersion == nil && updater.canPerformUpdateAction, "Preview completes and can be repeated")
        precondition(!UserDefaults.standard.bool(forKey: "SUHasLaunchedBefore"), "Preview never starts Sparkle")
        precondition(UserDefaults.standard.object(forKey: "SULastCheckTime") == nil, "Preview never starts a Sparkle check")
        print("Updater preview test passed")
    }

    @MainActor static func runTests() async throws {
        let testDomain = Bundle.main.bundleIdentifier!
        precondition(testDomain.hasPrefix("sh.zshell.tests."), "tests must have an isolated app identity")
        defer { UserDefaults.standard.removePersistentDomain(forName: testDomain) }
        var passed = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                print("Updater test failed: \(message)")
                exit(1)
            }
            passed += 1
        }
        let infoData = try Data(contentsOf: URL(fileURLWithPath: "mac/zshell/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as! [String: Any]
        expect(info["SUPublicEDKey"] as? String == "94CIcriCuNHELX8l1CQPW2XUsrBcqp0mr++vw9tXB0Q=", "release public key must not rotate")
        expect(info["SURequireSignedFeed"] as? Bool == true, "signed feeds required")
        expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true, "verify ZIP before extracting")
        for architecture in ["arm64", "x86_64"] {
            for slices in [1, 2] {
                let config = UpdateFeedConfiguration(infoDictionary: info, architecture: architecture, installedSliceCount: slices)!
                let file = slices == 1 ? "appcast-\(architecture).xml" : "appcast.xml"
                expect(
                    config.primary.absoluteString == "https://gitee.com/wzz6423/zshell/releases/download/update-release/\(file)",
                    "Gitee feed architecture")
                expect(
                    config.fallback.absoluteString == "https://github.com/wzz6423/zshell/releases/latest/download/\(file)",
                    "GitHub feed architecture")
            }
        }
        for key in ["SUPublicEDKey", "SUFeedURL", "ZshellReleaseFallbackAppcastURL"] {
            var invalid = info
            invalid.removeValue(forKey: key)
            expect(UpdateFeedConfiguration(infoDictionary: invalid) == nil, "reject missing \(key)")
            invalid[key] = key == "SUPublicEDKey" ? "invalid" : "http://example.com/appcast.xml"
            expect(UpdateFeedConfiguration(infoDictionary: invalid) == nil, "reject invalid \(key)")
        }
        expect(UpdateFeedConfiguration(infoDictionary: info, architecture: "unknown") == nil, "reject unknown architecture")
        expect(["arm64", "x86_64"].contains(UpdateFeedConfiguration.hostArchitecture), "supported host architecture")
        var state = UpdateFeedFallbackState()
        expect(!state.finishCheck(failed: false), "success does not retry")
        expect(state.finishCheck(failed: true), "feed load failure retries")
        expect(state.isUsingFallback, "retry selects fallback")
        expect(!state.finishCheck(failed: true), "fallback failure cannot retry twice")
        state.beginCheck()
        expect(!state.isUsingFallback, "next check starts on its primary mirror")
        state.didLoadAppcast()
        expect(!state.finishCheck(failed: true), "post-appcast non-download errors do not retry")
        state.downloadFailed()
        expect(state.finishCheck(failed: false), "download failure retries even if cycle error is nil")
        expect(!state.canRetryFallback, "download fallback is bounded")
        state.beginCheck()
        state.didLoadAppcast()
        expect(!state.finishCheck(failed: false), "no update found does not retry")

        for (country, region, expected) in [
            ("CN", "US", UpdateFeedPreference.giteeFirst),
            (" us\n", "CN", .githubFirst),
            (nil, "CN", .giteeFirst),
            (nil, "JP", .githubFirst),
            ("unknown", "GB", .githubFirst),
            ("<html>failure</html>", "CN", .giteeFirst),
            ("ZZ", "US", .githubFirst),
            (nil, nil, .giteeFirst),
        ] {
            expect(
                UpdateFeedPreference(countryCode: country, systemRegionCode: region) == expected,
                "IP country wins and invalid results fall back to the system region")
        }

        var clock = Date()
        var lookups = 0
        var nextCountry: String? = "US"
        let resolver = UpdateFeedResolver(
            loadCountryCode: {
                lookups += 1; return nextCountry
            },
            systemRegionCode: { "CN" }, now: { clock })
        expect(lookups == 0, "constructing resolver does not query the network")
        var resolved: UpdateFeedPreference?
        await resolver.resolve(manual: false) { resolved = $0 }?.value
        expect(resolved == .githubFirst && lookups == 1, "resolves IP country asynchronously")
        clock += UpdateFeedResolver.cacheLifetime - 1
        expect(
            resolver.resolve(manual: true) { resolved = $0 } == nil && lookups == 1,
            "manual check shares unexpired background lookup")
        clock += 1
        nextCountry = nil
        expect(resolver.preference == nil, "country cache expires after thirty minutes")
        await resolver.resolve(manual: true) { resolved = $0 }?.value
        expect(resolved == .giteeFirst && lookups == 2, "expired lookup failure uses system region")
        clock += UpdateFeedResolver.cacheLifetime - 1
        expect(resolver.preference == .giteeFirst, "failed lookup is also cached to avoid repeated requests")

        let pendingLookup = PendingCountryLookup()
        let pendingResolver = UpdateFeedResolver(loadCountryCode: { await pendingLookup.load() }, systemRegionCode: { "CN" })
        var automaticCalls = 0
        var manualCalls = 0
        let automaticTask = pendingResolver.resolve(manual: false) { _ in automaticCalls += 1 }
        try await waitUntil { pendingLookup.continuations.count == 1 }
        let manualTask = pendingResolver.resolve(manual: true) { _ in manualCalls += 1 }
        pendingResolver.cancelAutomaticCheck()
        pendingLookup.continuations.removeFirst().resume(returning: "US")
        await automaticTask?.value
        await manualTask?.value
        expect(automaticCalls == 0 && manualCalls == 1, "disabling automatic checks preserves pending manual check")

        let canceledLookup = PendingCountryLookup()
        let canceledResolver = UpdateFeedResolver(loadCountryCode: { await canceledLookup.load() }, systemRegionCode: { "US" })
        let canceledTask = canceledResolver.resolve(manual: false) { _ in automaticCalls += 1 }
        try await waitUntil { canceledLookup.continuations.count == 1 }
        canceledResolver.cancelAutomaticCheck()
        expect(canceledResolver.preference == nil, "canceling background lookup leaves no cached country")
        let restartedTask = canceledResolver.resolve(manual: true) { resolved = $0 }
        try await waitUntil { canceledLookup.continuations.count == 2 }
        canceledLookup.continuations.removeLast().resume(returning: "US")
        await restartedTask?.value
        expect(resolved == .githubFirst, "manual lookup can restart before canceled request finishes")
        canceledLookup.continuations.removeFirst().resume(returning: "CN")
        await canceledTask?.value
        expect(
            automaticCalls == 0 && canceledResolver.preference == .githubFirst,
            "late canceled background result cannot replace newer manual country or resume a check")

        let configuration = UpdateFeedConfiguration(infoDictionary: info, architecture: "arm64", installedSliceCount: 1)!
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        for country in ["CN", "US"] {
            var checkClock = Date()
            var checkCountry = country
            let checkResolver = UpdateFeedResolver(loadCountryCode: { checkCountry }, systemRegionCode: { "CN" }, now: { checkClock })
            await checkResolver.resolve(manual: true) { _ in }?.value
            let delegate = UpdateFeedDelegate(configuration: configuration, resolver: checkResolver)
            let driver = UpdateUserDriver { delegate.shouldSuppressUpdaterError }
            let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
            updater.automaticallyChecksForUpdates = true
            var fallbackChecks: [SPUUpdateCheck] = []
            delegate.onCheckRequested = { fallbackChecks.append($0) }
            let preference = UpdateFeedPreference(countryCode: country, systemRegionCode: nil)
            for kind in [SPUUpdateCheck.updates, .updatesInBackground, .updateInformation] {
                expect(allowsCheck(delegate, updater, kind), "allows initial check")
                expect(
                    delegate.feedURLString(for: updater)
                        == configuration.url(preference: preference, isUsingFallback: false).absoluteString,
                    "country selects primary mirror")
                var acknowledged = false
                driver.showUpdaterError(failure) { acknowledged = true }
                expect(acknowledged, "primary error acknowledged to allow fallback")
                delegate.updater(updater, didFinishUpdateCycleFor: kind, error: failure)
                expect(fallbackChecks.last == kind, "preserves check type")
                // Expiry and a changed exit country cannot reorder an already-started fallback.
                checkClock += UpdateFeedResolver.cacheLifetime
                checkCountry = country == "CN" ? "US" : "CN"
                await checkResolver.resolve(manual: true) { _ in }?.value
                expect(allowsCheck(delegate, updater, kind), "allows fallback check")
                expect(
                    delegate.feedURLString(for: updater) == configuration.url(preference: preference, isUsingFallback: true).absoluteString,
                    "fallback keeps original cycle order")
                expect(!delegate.shouldSuppressUpdaterError, "fallback error remains visible")
                let count = fallbackChecks.count
                delegate.updater(updater, didFinishUpdateCycleFor: kind, error: failure)
                expect(fallbackChecks.count == count, "does not loop after fallback failure")
                checkClock += UpdateFeedResolver.cacheLifetime
                checkCountry = country
                await checkResolver.resolve(manual: true) { _ in }?.value
            }
        }

        let supersededLookup = PendingCountryLookup()
        var supersededClock = Date()
        let supersededResolver = UpdateFeedResolver(
            loadCountryCode: { await supersededLookup.load() },
            systemRegionCode: { "CN" }, now: { supersededClock })
        let initialLookup = supersededResolver.resolve(manual: false) { _ in }
        try await waitUntil { supersededLookup.continuations.count == 1 }
        supersededLookup.continuations.removeFirst().resume(returning: "US")
        await initialLookup?.value
        let supersededDelegate = UpdateFeedDelegate(configuration: configuration, resolver: supersededResolver)
        let supersededDriver = UpdateUserDriver { supersededDelegate.shouldSuppressUpdaterError }
        let supersededUpdater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: supersededDriver, delegate: supersededDelegate)
        supersededUpdater.automaticallyChecksForUpdates = true
        var supersededChecks: [SPUUpdateCheck] = []
        supersededDelegate.onCheckRequested = { supersededChecks.append($0) }
        expect(allowsCheck(supersededDelegate, supersededUpdater, .updatesInBackground), "allows background check before manual request")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: failure)
        expect(supersededChecks == [.updatesInBackground], "background failure queues one fallback")
        supersededChecks.removeAll()
        supersededClock += UpdateFeedResolver.cacheLifetime
        expect(!allowsCheck(supersededDelegate, supersededUpdater, .updates), "new manual check waits for expired country lookup")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updates, error: nil)
        try await waitUntil { supersededLookup.continuations.count == 1 }
        expect(
            !allowsCheck(supersededDelegate, supersededUpdater, .updatesInBackground),
            "superseded background fallback cannot bypass a pending manual country lookup")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: nil)
        supersededLookup.continuations.removeFirst().resume(returning: "US")
        try await waitUntil { supersededChecks.count == 1 }
        expect(supersededChecks == [.updates], "manual check supersedes the old background fallback")
        expect(allowsCheck(supersededDelegate, supersededUpdater, .updates), "superseding manual check can resume")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updates, error: nil)
        supersededChecks.removeAll()
        expect(allowsCheck(supersededDelegate, supersededUpdater, .updatesInBackground), "allows next scheduled check")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: failure)
        expect(supersededChecks == [.updatesInBackground], "scheduled failure requests fallback before checks are disabled")
        supersededUpdater.automaticallyChecksForUpdates = false
        supersededDelegate.cancelAutomaticCheck()
        expect(
            supersededDelegate.feedURLString(for: supersededUpdater) == configuration.fallback.absoluteString,
            "disabling automatic checks clears the queued fallback mirror")
        expect(!allowsCheck(supersededDelegate, supersededUpdater, .updatesInBackground), "canceled background fallback cannot start")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: nil)
        expect(supersededChecks.count == 1, "canceled background fallback cannot schedule another check")
        supersededChecks.removeAll()
        expect(allowsCheck(supersededDelegate, supersededUpdater, .updates), "manual check still works with scheduled checks disabled")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updates, error: failure)
        supersededDelegate.cancelAutomaticCheck()
        expect(
            supersededChecks == [.updates] && allowsCheck(supersededDelegate, supersededUpdater, .updates),
            "disabling scheduled checks preserves a requested manual fallback")
        expect(
            supersededDelegate.feedURLString(for: supersededUpdater) == configuration.primary.absoluteString,
            "manual fallback keeps the second mirror while automatic checks are disabled")
        supersededDelegate.updater(supersededUpdater, didFinishUpdateCycleFor: .updates, error: failure)
        expect(supersededChecks.count == 1, "manual fallback remains bounded when automatic checks are disabled")

        let deferredLookup = PendingCountryLookup()
        let deferredResolver = UpdateFeedResolver(loadCountryCode: { await deferredLookup.load() }, systemRegionCode: { "CN" })
        let deferredDelegate = UpdateFeedDelegate(configuration: configuration, resolver: deferredResolver)
        let deferredDriver = UpdateUserDriver { deferredDelegate.shouldSuppressUpdaterError }
        let deferredUpdater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main, userDriver: deferredDriver, delegate: deferredDelegate)
        deferredUpdater.automaticallyChecksForUpdates = false
        var requestedChecks: [SPUUpdateCheck] = []
        deferredDelegate.onCheckRequested = { requestedChecks.append($0) }
        expect(
            !allowsCheck(deferredDelegate, deferredUpdater, .updatesInBackground),
            "disabled scheduled checks are rejected before region lookup")
        deferredDelegate.updater(deferredUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: nil)
        await Task.yield()
        expect(deferredLookup.continuations.isEmpty, "disabled automatic checking makes no country request")
        do {
            try deferredDelegate.updater(deferredUpdater, mayPerform: .updates)
            preconditionFailure("manual check must wait for region when automatic checks are off")
        } catch {
            let deferredError = error as NSError
            expect(
                deferredError.domain == SUSparkleErrorDomain
                    && deferredError.code == Int(SUError.installationCanceledError.rawValue),
                "region deferral uses Sparkle's silent cancellation error")
            deferredDelegate.updater(deferredUpdater, didFinishUpdateCycleFor: .updates, error: deferredError)
        }
        try await waitUntil { deferredLookup.continuations.count == 1 }
        deferredLookup.continuations.removeFirst().resume(returning: "US")
        try await waitUntil { requestedChecks.count == 1 }
        expect(requestedChecks == [.updates], "region resolution resumes exactly one manual check")
        expect(allowsCheck(deferredDelegate, deferredUpdater, .updates), "resolved manual check proceeds")
        expect(
            deferredDelegate.feedURLString(for: deferredUpdater) == configuration.fallback.absoluteString,
            "resolved overseas check uses GitHub first")

        let installDelegate = UpdateFeedDelegate(configuration: configuration)
        let installDriver = UpdateUserDriver { false }
        let installUpdater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: installDriver, delegate: installDelegate)
        let feed = try XMLDocument(contentsOf: URL(fileURLWithPath: "mac/tests/fixtures/appcast-v0.1.22.xml"))
        let item = try feed.nodes(forXPath: "/rss/channel/item").first as! XMLElement
        let description = item.elements(forName: "description")[0]
        let updateItem = SUAppcastItem(dictionary: [
            "enclosure": ["url": item.elements(forName: "enclosure")[0].attribute(forName: "url")!.stringValue!],
            "sparkle:version": item.elements(forName: "sparkle:version")[0].stringValue!,
            "sparkle:shortVersionString": item.elements(forName: "sparkle:shortVersionString")[0].stringValue!,
            "description": ["content": description.stringValue!, "format": description.attribute(forName: "sparkle:format")!.stringValue!],
        ])!
        var availableVersion: String?
        installDelegate.onAvailableUpdateChanged = { availableVersion = $0 }
        installDelegate.updater(installUpdater, didFindValidUpdate: updateItem)
        expect(availableVersion == "0.1.22", "valid update exposes its version to the sidebar")
        installDelegate.updaterDidNotFindUpdate(installUpdater, error: failure)
        expect(availableVersion == nil, "no update clears the sidebar indicator")
        var installations = 0
        let install = { installations += 1 }
        installUpdater.automaticallyChecksForUpdates = true
        installUpdater.automaticallyDownloadsUpdates = false
        expect(
            !installDelegate.updater(
                installUpdater, willInstallUpdateOnQuit: updateItem,
                immediateInstallationBlock: install), "auto restart requires opt-in")
        expect(installations == 0, "opt-out must not invoke the installation handler")
        installUpdater.automaticallyDownloadsUpdates = true
        expect(
            !installDelegate.updater(
                installUpdater, willInstallUpdateOnQuit: updateItem,
                immediateInstallationBlock: install), "downloads leave install-on-quit under Sparkle's control")
        expect(installations == 0, "downloads alone must not restart the app")
        var autoInstall = true
        installDelegate.shouldAutomaticallyInstall = { autoInstall }
        expect(
            installDelegate.updater(
                installUpdater, willInstallUpdateOnQuit: updateItem,
                immediateInstallationBlock: install), "opt-in takes ownership of installation")
        expect(installations == 1, "prepared update installs and relaunches immediately")
        installDelegate.installAndRelaunch?()
        expect(installations == 2, "a canceled termination can be retried from the sidebar")
        installDelegate.installUpdate()
        installDelegate.installUpdate()
        expect(installations == 4, "Sparkle's install-on-quit handler remains available for canceled termination retries")
        installDelegate.updater(installUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: nil)
        expect(installDelegate.installAndRelaunch == nil, "completed cycles release the installation handler")
        autoInstall = false
        expect(
            !installDelegate.updater(
                installUpdater, willInstallUpdateOnQuit: updateItem,
                immediateInstallationBlock: install), "disabling automatic installation retains manual installation")
        expect(installations == 4, "installation opt-out must not invoke the handler")
        autoInstall = true
        installUpdater.automaticallyChecksForUpdates = false
        expect(
            !installDelegate.updater(
                installUpdater, willInstallUpdateOnQuit: updateItem,
                immediateInstallationBlock: install), "disabled checks prevent auto restart")
        expect(installations == 4, "disabling checks during download must not restart the app")
        var disabledCyclePhase: UpdatePhase?
        installDelegate.onPhaseChanged = { disabledCyclePhase = $0 }
        installDelegate.updater(installUpdater, didFinishUpdateCycleFor: .updatesInBackground, error: failure)
        expect(disabledCyclePhase == .idle, "a failed background cycle releases the check button after opt-out")

        let embeddedDriver = UpdateUserDriver { false }
        var cancellations = 0
        embeddedDriver.showUserInitiatedUpdateCheck { cancellations += 1 }
        expect(embeddedDriver.phase == .checking && embeddedDriver.canCancelUpdate, "manual check is cancellable inline")
        embeddedDriver.cancelUpdate()
        embeddedDriver.cancelUpdate()
        expect(cancellations == 1 && embeddedDriver.phase == .idle, "check cancellation is consumed once")
        embeddedDriver.showDownloadInitiated { cancellations += 1 }
        embeddedDriver.showDownloadDidReceiveData(ofLength: 10)
        expect(embeddedDriver.downloadProgress == nil, "unknown content length has no fabricated progress")
        embeddedDriver.showDownloadDidReceiveExpectedContentLength(100)
        embeddedDriver.showDownloadDidReceiveData(ofLength: 30)
        expect(embeddedDriver.downloadProgress == 0.4, "download progress accumulates incremental bytes")
        embeddedDriver.showDownloadDidReceiveExpectedContentLength(200)
        expect(embeddedDriver.downloadProgress == 0.2, "revised content length recalculates progress")
        embeddedDriver.showDownloadDidReceiveExpectedContentLength(0)
        expect(embeddedDriver.downloadProgress == nil, "zero content length restores indeterminate progress")
        embeddedDriver.cancelUpdate()
        expect(cancellations == 2 && !embeddedDriver.canCancelUpdate, "download cancellation consumes its callback")
        embeddedDriver.showDownloadDidReceiveExpectedContentLength(100)
        embeddedDriver.showDownloadDidReceiveData(ofLength: 50)
        expect(embeddedDriver.downloadProgress == nil, "late download progress cannot revive canceled progress")
        embeddedDriver.showDownloadInitiated {}
        embeddedDriver.showDownloadDidReceiveExpectedContentLength(10)
        embeddedDriver.showDownloadDidReceiveData(ofLength: UInt64.max)
        embeddedDriver.showDownloadDidReceiveData(ofLength: 1)
        expect(embeddedDriver.downloadProgress == 1, "oversized and overflow progress stays bounded")
        embeddedDriver.showDownloadDidStartExtractingUpdate()
        expect(embeddedDriver.phase == .extracting && !embeddedDriver.canCancelUpdate, "extraction clears download cancellation")
        var choices: [SPUUserUpdateChoice] = []
        embeddedDriver.showReady(toInstallAndRelaunch: { choices.append($0) })
        embeddedDriver.performUpdateAction()
        embeddedDriver.performUpdateAction()
        expect(choices == [.install] && embeddedDriver.phase == .installing, "installation choice is consumed once")
        embeddedDriver.showUpdaterError(failure) { cancellations += 1 }
        expect(embeddedDriver.phase == .failed && embeddedDriver.errorMessage != nil, "inline failure exposes its message")
        expect(!embeddedDriver.canPerformUpdateAction && !embeddedDriver.canCancelUpdate, "failure clears stale actions")
        embeddedDriver.dismissUpdateInstallation()
        expect(embeddedDriver.phase == .failed, "Sparkle dismissal preserves the inline error")
        let noUpdate = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
        embeddedDriver.showUpdateNotFoundWithError(noUpdate) {}
        expect(embeddedDriver.phase == .upToDate && embeddedDriver.errorMessage == nil, "no update clears the previous error")
        let unsupported = NSError(
            domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue),
            userInfo: [
                SPUNoUpdateFoundReasonKey: Int(SPUNoUpdateFoundReason.systemIsTooOld.rawValue),
                NSLocalizedDescriptionKey: "This update requires a newer version of macOS.",
            ])
        embeddedDriver.foundUpdate(updateItem)
        let history = try Data(contentsOf: URL(fileURLWithPath: "CHANGELOG.md"))
        let published = UpdateChangelogParser.parse(history)?.first { $0.version == updateItem.displayVersionString }
        expect(published?.notes.count == 23, "the v0.1.22 changelog has 23 entries")
        expect(
            embeddedDriver.releaseNotes == published?.notes, "v0.1.22 appcast entries match the changelog without the installation footer")
        expect(
            embeddedDriver.releaseNotes.contains(
                "Align browser settings actions to the upper-left of their group, with wrapping at narrow window widths."),
            "wrapped Markdown lines form one note without a bullet prefix")
        embeddedDriver.showUpdateNotFoundWithError(unsupported) {}
        expect(
            embeddedDriver.phase == .failed && embeddedDriver.errorMessage == unsupported.localizedDescription
                && embeddedDriver.availableUpdateVersion == nil,
            "an incompatible update keeps Sparkle's explanation visible and clears the update indicator")
        embeddedDriver.foundUpdate(updateItem)
        embeddedDriver.setPhase(.upToDate)
        expect(embeddedDriver.availableUpdateVersion == nil && embeddedDriver.releaseNotes.isEmpty, "no update clears the previous release")
        embeddedDriver.showUserInitiatedUpdateCheck {}
        embeddedDriver.dismissUpdateInstallation()
        expect(embeddedDriver.phase == .checking, "region deferral keeps the inline check visible")
        var retryTerminations = 0
        embeddedDriver.showInstallingUpdate(withApplicationTerminated: false) { retryTerminations += 1 }
        embeddedDriver.performUpdateAction()
        embeddedDriver.performUpdateAction()
        expect(retryTerminations == 2, "termination can be retried after the app cancels quitting")
        embeddedDriver.dismissUpdateInstallation()
        expect(!embeddedDriver.canPerformUpdateAction, "session dismissal releases termination retry")
        embeddedDriver.setPhase(.downloading)
        expect(embeddedDriver.downloadProgress == nil, "background download stays indeterminate")
        expect(
            UpdateUserDriver.parseReleaseNotes("# Changes\nA short update.", format: "markdown") == ["A short update."],
            "Markdown prose survives without its heading")
        expect(UpdateUserDriver.parseReleaseNotes("### Added", format: "markdown").isEmpty, "empty sections have no notes")
        expect(
            UpdateUserDriver.parseReleaseNotes("* One\r\n  wrapped line.\r\n+ Two.\r\n\r\nFooter", format: "text/markdown; charset=utf-8")
                == ["One wrapped line.", "Two."], "downloaded Markdown respects item and paragraph boundaries")
        expect(
            UpdateUserDriver.parseReleaseNotes(" First \n\nSecond", format: "text/plain") == ["First", "Second"],
            "plain-text notes retain separate lines")
        expect(
            UpdateUserDriver.parseReleaseNotes(
                "<p>Safe &amp; local</p><script>network()</script><img src='https://example.com'><p>More</p>", format: "text/html")
                == ["Safe & local", "More"],
            "HTML notes become inert text without scripts or resources")
        expect(UpdateUserDriver.parseReleaseNotes("binary", format: "application/octet-stream").isEmpty, "non-text notes are rejected")
        expect(
            UpdateUserDriver.parseReleaseNotes(String(repeating: "a", count: 1_000_001), format: "plain-text").isEmpty,
            "release note text is bounded")
        let changelogMarkdown = "## [1.2.3]\n\n### Added\n- A setting for updates.\n  It follows the selected language.\n"
        let changelog = UpdateChangelogParser.parse(Data(changelogMarkdown.utf8))
        expect(
            changelog == [UpdateChangelogRelease(version: "1.2.3", notes: ["A setting for updates. It follows the selected language."])],
            "release notes parse into versioned entries")
        let changelogContent = UpdateChangelogContent(releases: changelog ?? [], isTranslated: true)
        let encodedChangelog = try JSONEncoder().encode(changelogContent)
        let decodedChangelog = try JSONDecoder().decode(UpdateChangelogContent.self, from: encodedChangelog)
        expect(
            decodedChangelog == changelogContent,
            "translated release notes survive the cache format")
        let legacyCacheJSON = #"{"releases":[{"version":"1.2.3","notes":["Note"]}],"isTranslated":false}"#
        let decodedLegacy = try JSONDecoder().decode(UpdateChangelogContent.self, from: Data(legacyCacheJSON.utf8))
        expect(
            decodedLegacy.releases.count == 1 && !decodedLegacy.isTranslated && decodedLegacy.intervals.isEmpty,
            "older per-language caches without intervals still decode cleanly")
        let intervalJSON = """
            {
              "intervals": [
                {"from": "v0.1.23", "to": "V0.1.24", "commits": 79, "days": 14, "contributors": [" @wzz6423 ", "WZZ6423", "dependabot[bot]", "-bad", "octo-cat"]},
                {"from": "0.1.23", "to": "0.1.24", "commits": 1, "days": 1, "contributors": ["ignored"]},
                {"from": "0.1.22", "to": "0.1.23", "commits": -1, "days": 2, "contributors": ["wzz6423"]},
                {"from": "0.1.22", "to": "0.1.22", "commits": 5, "days": 1, "contributors": ["wzz6423"]},
                {"from": "0.1.21", "to": "0.1.22", "commits": 52, "days": 1, "contributors": []}
              ]
            }
            """
        let parsedIntervals = UpdateReleaseIntervalsParser.parse(Data(intervalJSON.utf8))
        expect(
            parsedIntervals == [
                UpdateReleaseInterval(from: "0.1.23", to: "0.1.24", commits: 79, days: 14, contributors: ["wzz6423", "octo-cat"]),
                UpdateReleaseInterval(from: "0.1.21", to: "0.1.22", commits: 52, days: 1, contributors: []),
            ],
            "interval parser normalizes versions, filters invalid logins, deduplicates, and skips malformed entries")
        expect(UpdateReleaseIntervalsParser.parse(Data("not json".utf8)) == nil, "interval parser rejects invalid JSON")
        expect(UpdateReleaseIntervalsParser.parse(Data(#"{"wrong":[]}"#.utf8)) == nil, "interval parser rejects missing intervals key")
        expect(
            UpdateReleaseIntervalsParser.parse(Data(repeating: 0x20, count: UpdateReleaseIntervalsParser.maximumBytes + 1)) == nil,
            "interval parser bounds payload size")
        let mergedIntervals = UpdateReleaseIntervalsParser.merge(
            base: [
                UpdateReleaseInterval(from: "0.1.23", to: "0.1.24", commits: 10, days: 2, contributors: ["old"]),
                UpdateReleaseInterval(from: "0.1.22", to: "0.1.23", commits: 12, days: 2, contributors: ["wzz6423"]),
            ],
            overriding: [
                UpdateReleaseInterval(from: "v0.1.23", to: "v0.1.24", commits: 79, days: 14, contributors: ["wzz6423"])
            ])
        expect(
            mergedIntervals == [
                UpdateReleaseInterval(from: "0.1.23", to: "0.1.24", commits: 79, days: 14, contributors: ["wzz6423"]),
                UpdateReleaseInterval(from: "0.1.22", to: "0.1.23", commits: 12, days: 2, contributors: ["wzz6423"]),
            ],
            "interval merge prefers overriding entries and retains missing base entries")
        let repoIntervalsData = try Data(contentsOf: URL(fileURLWithPath: "mac/zshell/ReleaseIntervals.json"))
        let repoIntervals = UpdateReleaseIntervalsParser.parse(repoIntervalsData) ?? []
        let repoIntervalKeys = Set(repoIntervals.map(\.key))
        let allPublished = UpdateChangelogParser.parse(history) ?? []
        expect(allPublished.count >= 2, "CHANGELOG.md contains at least two releases")
        for index in 0 ..< (allPublished.count - 1) {
            let key = UpdateReleaseInterval.Key(from: allPublished[index + 1].version, to: allPublished[index].version)
            expect(repoIntervalKeys.contains(key), "ReleaseIntervals.json covers \(key.from) -> \(key.to)")
        }
        for (stage, expectedPhase) in [
            (SPUUserUpdateStage.notDownloaded, UpdatePhase.available), (.downloaded, .readyToInstall), (.installing, .readyToInstall),
        ] {
            let updateState = SPUUserUpdateState(coder: UpdaterStateCoder(stage: stage))!
            embeddedDriver.showUpdateFound(with: updateItem, state: updateState) { choices.append($0) }
            expect(embeddedDriver.phase == expectedPhase, "public Sparkle stage maps to inline update phase")
            embeddedDriver.performUpdateAction()
            embeddedDriver.performUpdateAction()
        }
        expect(choices == [.install, .install, .install, .install], "found update action replies once for each Sparkle stage")
        let skippableState = SPUUserUpdateState(coder: UpdaterStateCoder(stage: .notDownloaded))!
        embeddedDriver.showUpdateFound(with: updateItem, state: skippableState) { choices.append($0) }
        expect(embeddedDriver.canSkipUpdate, "a regular available update can be skipped")
        embeddedDriver.skipUpdate()
        embeddedDriver.skipUpdate()
        expect(
            choices == [.install, .install, .install, .install, .skip]
                && embeddedDriver.phase == .idle && embeddedDriver.availableUpdateVersion == nil,
            "skipping consumes the reply and removes the available version")
        var finalErrors = 0
        let errorDelegate = UpdateFeedDelegate(configuration: configuration, resolver: resolver)
        errorDelegate.onCycleError = { _ in finalErrors += 1 }
        expect(allowsCheck(errorDelegate, installUpdater, .updates), "error test starts a manual cycle")
        errorDelegate.updater(installUpdater, didFinishUpdateCycleFor: .updates, error: failure)
        expect(finalErrors == 0, "primary failure waits for mirror fallback")
        expect(allowsCheck(errorDelegate, installUpdater, .updates), "error test starts fallback")
        errorDelegate.updater(installUpdater, didFinishUpdateCycleFor: .updates, error: failure)
        expect(finalErrors == 1, "both mirrors failing exposes one final error")
        var canceledRetries = 0
        errorDelegate.onCheckRequested = { _ in canceledRetries += 1 }
        errorDelegate.cancelCheck()
        errorDelegate.updater(installUpdater, didFinishUpdateCycleFor: .updates, error: failure)
        expect(canceledRetries == 0 && finalErrors == 1, "canceling suppresses fallback and late cycle errors")
        let settingsPresentations = SettingsWindowController.shared.presentations
        expect(!Updater.shared.isPreviewingUpdate && !Updater.shared.canCheckForUpdates, "ordinary Debug keeps Sparkle disabled")
        expect(!Updater.shared.consumeUpdateNotice(), "ordinary Debug does not show an update notice")
        Updater.shared.checkForUpdates()
        expect(SettingsWindowController.shared.presentations == settingsPresentations + 1, "checking opens the inline updates settings")
        expect(Updater.shared.phase == .idle, "ordinary Debug does not run a check")

        let integrationLookup = PendingCountryLookup()
        var integrationClock = Date()
        let integrationResolver = UpdateFeedResolver(
            loadCountryCode: { await integrationLookup.load() },
            systemRegionCode: { "US" }, now: { integrationClock })
        let integrationDelegate = UpdateFeedDelegate(configuration: configuration, resolver: integrationResolver)
        for selector in [
            "updater:mayPerformUpdateCheck:error:", "feedURLStringForUpdater:",
            "updater:didFinishLoadingAppcast:", "updater:failedToDownloadUpdate:error:",
            "updater:didFinishUpdateCycleForUpdateCheck:error:", "updater:didFindValidUpdate:",
            "updaterDidNotFindUpdate:error:", "updater:userDidMakeChoice:forUpdate:state:",
            "updater:willInstallUpdateOnQuit:immediateInstallationBlock:",
            "updater:willDownloadUpdate:withRequest:", "updater:willExtractUpdate:",
        ] {
            expect(
                integrationDelegate.responds(to: NSSelectorFromString(selector)),
                "Swift delegate implements Sparkle's Objective-C callback \(selector)")
        }
        let integrationDriver = RecordingUserDriver(hostBundle: .main, delegate: nil)
        let integrationUpdater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main, userDriver: integrationDriver, delegate: integrationDelegate)
        integrationUpdater.automaticallyChecksForUpdates = false
        var integrationChecks: [SPUUpdateCheck] = []
        integrationDelegate.onCheckRequested = { integrationChecks.append($0) }
        try integrationUpdater.start()
        try await waitUntil { integrationUpdater.canCheckForUpdates && !integrationUpdater.sessionInProgress }
        integrationUpdater.checkForUpdates()
        try await waitUntil { integrationLookup.continuations.count == 1 }
        expect(integrationDriver.errors.isEmpty, "real Sparkle silently defers for region lookup")
        try await waitUntil { !integrationUpdater.sessionInProgress }
        integrationLookup.continuations.removeFirst().resume(returning: "US")
        try await waitUntil { integrationChecks.count == 1 }
        expect(
            integrationChecks == [.updates] && integrationUpdater.canCheckForUpdates,
            "real Sparkle completes deferral and requests exactly one resumable manual check")
        integrationClock += UpdateFeedResolver.cacheLifetime
        integrationChecks.removeAll()
        integrationUpdater.automaticallyChecksForUpdates = true
        integrationUpdater.checkForUpdatesInBackground()
        try await waitUntil { integrationLookup.continuations.count == 1 }
        try await waitUntil { !integrationUpdater.sessionInProgress }
        integrationLookup.continuations.removeFirst().resume(returning: "CN")
        try await waitUntil { integrationChecks.count == 1 }
        expect(
            integrationChecks == [.updatesInBackground] && integrationUpdater.canCheckForUpdates,
            "real Sparkle reschedules its timer and requests one background continuation")
        integrationClock += UpdateFeedResolver.cacheLifetime
        integrationChecks.removeAll()
        integrationUpdater.checkForUpdatesInBackground()
        try await waitUntil { integrationLookup.continuations.count == 1 }
        try await waitUntil { !integrationUpdater.sessionInProgress }
        integrationUpdater.checkForUpdates()
        try await waitUntil { !integrationUpdater.sessionInProgress }
        expect(integrationLookup.continuations.count == 1, "real manual and scheduled checks share one pending country request")
        integrationLookup.continuations.removeFirst().resume(returning: "US")
        try await waitUntil { integrationChecks.count == 1 }
        expect(integrationChecks == [.updates], "real manual request supersedes a deferred scheduled check")
        expect(integrationDriver.errors.isEmpty, "real manual and scheduled deferrals show no errors")
        integrationUpdater.automaticallyChecksForUpdates = false

        #if DEBUG
            let debugCountry = await UpdateFeedResolver.countryCodeForCurrentIP()
            expect(debugCountry == nil, "Debug country lookup is disabled")
        #endif
        print("Updater tests: \(passed) passed, 0 failed")
    }

    @MainActor static func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0 ..< 1200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for asynchronous updater behavior at line \(line)")
    }

    @MainActor static func allowsCheck(
        _ delegate: UpdateFeedDelegate, _ updater: SPUUpdater,
        _ check: SPUUpdateCheck
    ) -> Bool {
        do {
            try delegate.updater(updater, mayPerform: check)
            return true
        } catch {
            return false
        }
    }
}

private final class UpdaterStateCoder: NSCoder {
    let stage: SPUUserUpdateStage
    init(stage: SPUUserUpdateStage) { self.stage = stage }
    override var allowsKeyedCoding: Bool { true }
    override func decodeInteger(forKey key: String) -> Int { stage.rawValue }
    override func decodeBool(forKey key: String) -> Bool { true }
}

@MainActor
private final class PendingCountryLookup {
    var continuations: [CheckedContinuation<String?, Never>] = []

    func load() async -> String? {
        await withCheckedContinuation { continuations.append($0) }
    }
}

@MainActor
private final class RecordingUserDriver: SPUStandardUserDriver {
    var errors: [Error] = []

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        errors.append(error)
        acknowledgement()
    }
}
