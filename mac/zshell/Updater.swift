//
//  Updater.swift
//  zshell
//

import AppKit
import Combine
import CryptoKit
import Foundation
import Sparkle
import Translation

enum UpdateFeedPreference {
    case giteeFirst
    case githubFirst

    init(countryCode: String?, systemRegionCode: String?) {
        let region = Self.normalizedCountryCode(countryCode) ?? Self.normalizedCountryCode(systemRegionCode)
        self = region == nil || region == "CN" ? .giteeFirst : .githubFirst
    }

    static func normalizedCountryCode(_ value: String?) -> String? {
        guard let code = value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            code.count == 2, Locale.Region.isoRegions.contains(where: { $0.identifier == code })
        else { return nil }
        return code
    }
}

@MainActor
final class UpdateFeedResolver {
    static let cacheLifetime: TimeInterval = 30 * 60
    static let requestTimeout: TimeInterval = 5

    private let loadCountryCode: () async -> String?
    private let systemRegionCode: () -> String?
    private let now: () -> Date
    private var cachedPreference: (value: UpdateFeedPreference, expires: Date)?
    private var task: Task<Void, Never>?
    private var automaticCheck: ((UpdateFeedPreference) -> Void)?
    private var manualCheck: ((UpdateFeedPreference) -> Void)?

    var preference: UpdateFeedPreference? {
        guard let cachedPreference, now() < cachedPreference.expires else { return nil }
        return cachedPreference.value
    }

    init(
        loadCountryCode: @escaping () async -> String? = { await countryCodeForCurrentIP() },
        systemRegionCode: @escaping () -> String? = { Locale.current.region?.identifier },
        now: @escaping () -> Date = Date.init
    ) {
        self.loadCountryCode = loadCountryCode
        self.systemRegionCode = systemRegionCode
        self.now = now
    }

    @discardableResult
    func resolve(manual: Bool, apply: @escaping (UpdateFeedPreference) -> Void) -> Task<Void, Never>? {
        if let preference {
            apply(preference)
            return nil
        }
        if manual {
            manualCheck = apply
        } else {
            automaticCheck = apply
        }
        if let task { return task }

        let task = Task { [weak self, loadCountryCode] in
            let countryCode = await loadCountryCode()
            guard !Task.isCancelled, let self else { return }
            let preference = UpdateFeedPreference(countryCode: countryCode, systemRegionCode: self.systemRegionCode())
            self.cachedPreference = (preference, self.now().addingTimeInterval(Self.cacheLifetime))
            self.task = nil
            // A user request supersedes a scheduled check sharing the same lookup.
            let check = self.manualCheck ?? self.automaticCheck
            self.manualCheck = nil
            self.automaticCheck = nil
            check?(preference)
        }
        self.task = task
        return task
    }

    func cancelAutomaticCheck() {
        automaticCheck = nil
        if manualCheck == nil {
            task?.cancel()
            task = nil
        }
    }

    func cancelCheck() {
        automaticCheck = nil
        manualCheck = nil
        task?.cancel()
        task = nil
    }

    static func countryCodeForCurrentIP() async -> String? {
        #if DEBUG
            return nil
        #else
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = requestTimeout
            configuration.timeoutIntervalForResource = requestTimeout
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: URL(string: "https://ipinfo.io/country")!)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = requestTimeout
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
                return UpdateFeedPreference.normalizedCountryCode(String(data: data, encoding: .utf8))
            } catch {
                return nil
            }
        #endif
    }
}

struct UpdateFeedConfiguration {
    let primary: URL
    let fallback: URL

    init?(
        infoDictionary: [String: Any],
        architecture: String = Self.hostArchitecture,
        installedSliceCount: Int = Bundle.main.executableArchitectures?.count ?? 1
    ) {
        guard let publicKey = infoDictionary["SUPublicEDKey"] as? String,
            Data(base64Encoded: publicKey)?.count == 32,
            let primary = Self.feedURL(infoDictionary["SUFeedURL"]),
            let fallback = Self.feedURL(infoDictionary["ZshellReleaseFallbackAppcastURL"]),
            ["arm64", "x86_64"].contains(architecture)
        else { return nil }

        // Universal installs retain their portability; only thin installs follow a slice feed.
        self.primary =
            installedSliceCount == 1
            ? primary.deletingLastPathComponent().appendingPathComponent("appcast-\(architecture).xml")
            : primary
        self.fallback =
            installedSliceCount == 1
            ? fallback.deletingLastPathComponent().appendingPathComponent("appcast-\(architecture).xml")
            : fallback
    }

    func url(preference: UpdateFeedPreference, isUsingFallback: Bool) -> URL {
        let useGitee = (preference == .giteeFirst) != isUsingFallback
        return useGitee ? primary : fallback
    }

    private static func feedURL(_ value: Any?) -> URL? {
        guard let value = value as? String,
            let url = URL(string: value),
            url.scheme == "https", url.host != nil
        else { return nil }
        return url
    }

    static var hostArchitecture: String {
        #if arch(arm64)
            return "arm64"
        #else
            // A thin Intel install running under Rosetta should migrate to native Apple silicon.
            var translated: Int32 = 0
            var size = MemoryLayout<Int32>.size
            let isTranslated =
                sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0
                && translated == 1
            return isTranslated ? "arm64" : "x86_64"
        #endif
    }
}

struct UpdateFeedFallbackState {
    private(set) var isUsingFallback = false
    private var hasLoadedAppcast = false
    private var didFailDownloadingUpdate = false

    var canRetryFallback: Bool {
        !isUsingFallback && (!hasLoadedAppcast || didFailDownloadingUpdate)
    }

    mutating func beginCheck() { self = Self() }
    mutating func didLoadAppcast() { hasLoadedAppcast = true }
    mutating func downloadFailed() { didFailDownloadingUpdate = true }

    mutating func finishCheck(failed: Bool) -> Bool {
        guard (failed || didFailDownloadingUpdate), canRetryFallback else { return false }
        isUsingFallback = true
        hasLoadedAppcast = false
        didFailDownloadingUpdate = false
        return true
    }
}

@MainActor
final class UpdateFeedDelegate: NSObject, SPUUpdaterDelegate {
    var onCheckRequested: ((SPUUpdateCheck) -> Void)?
    var onAvailableUpdateChanged: ((String?) -> Void)?
    var onUpdateFound: ((SUAppcastItem) -> Void)?
    var onUpdateNotFound: ((Error) -> Void)?
    var onPhaseChanged: ((UpdatePhase) -> Void)?
    var onCycleError: ((Error) -> Void)?
    var shouldAutomaticallyInstall: () -> Bool = { false }
    private(set) var installAndRelaunch: (() -> Void)?
    private let configuration: UpdateFeedConfiguration
    private let resolver: UpdateFeedResolver
    private var checkPreference = UpdateFeedPreference(countryCode: nil, systemRegionCode: Locale.current.region?.identifier)
    private var state = UpdateFeedFallbackState()
    private var fallbackRetryCheck: SPUUpdateCheck?
    private var isDeferringCheck = false
    private var deferredCheck: SPUUpdateCheck?
    private var canceled = false

    var shouldSuppressUpdaterError: Bool { state.canRetryFallback }

    init(configuration: UpdateFeedConfiguration, resolver: UpdateFeedResolver? = nil) {
        self.configuration = configuration
        self.resolver = resolver ?? UpdateFeedResolver()
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        configuration.url(preference: checkPreference, isUsingFallback: state.isUsingFallback).absoluteString
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updates || updater.automaticallyChecksForUpdates else {
            isDeferringCheck = true
            deferredCheck = nil
            throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue))
        }
        if fallbackRetryCheck == updateCheck {
            fallbackRetryCheck = nil
        } else {
            canceled = false
            fallbackRetryCheck = nil
            state.beginCheck()
            guard let preference = resolver.preference else {
                isDeferringCheck = true
                deferredCheck = updateCheck
                throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue))
            }
            checkPreference = preference
        }
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        state.didLoadAppcast()
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        onAvailableUpdateChanged?(item.displayVersionString)
        onUpdateFound?(item)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        onAvailableUpdateChanged?(nil)
        onUpdateNotFound?(error)
    }

    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
        forUpdate item: SUAppcastItem, state: SPUUserUpdateState
    ) {
        if choice == .skip { onAvailableUpdateChanged?(nil) }
    }

    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        onPhaseChanged?(.readyToInstall)
        guard updater.automaticallyChecksForUpdates, updater.automaticallyDownloadsUpdates, shouldAutomaticallyInstall() else {
            return false
        }
        // Keep Sparkle's handler available if the application cancels its first quit request.
        installAndRelaunch = immediateInstallHandler
        onPhaseChanged?(.installing)
        immediateInstallHandler()
        return true
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        onPhaseChanged?(.downloading)
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        onPhaseChanged?(.extracting)
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        state.downloadFailed()
    }

    func updater(
        _ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        installAndRelaunch = nil
        if canceled {
            canceled = false
            return
        }
        if isDeferringCheck {
            isDeferringCheck = false
            let check = deferredCheck
            deferredCheck = nil
            guard let check, check == .updates || updater.automaticallyChecksForUpdates else { return }
            // Sparkle treats cancellation as a silent deferral, without an error dialog.
            resolver.resolve(manual: check == .updates) { [weak self, weak updater] _ in
                guard let updater, check == .updates || updater.automaticallyChecksForUpdates else { return }
                self?.onCheckRequested?(check)
            }
            return
        }
        guard updateCheck == .updates || updater.automaticallyChecksForUpdates else {
            state.beginCheck()
            fallbackRetryCheck = nil
            if error != nil { onPhaseChanged?(.idle) }
            return
        }
        if state.finishCheck(failed: error != nil) {
            fallbackRetryCheck = updateCheck
            onCheckRequested?(updateCheck)
        } else {
            if let error {
                let code = (error as NSError).code
                if code == Int(SUError.installationCanceledError.rawValue) || code == Int(SUError.installationAuthorizeLaterError.rawValue)
                {
                    onPhaseChanged?(.idle)
                } else if code != Int(SUError.noUpdateError.rawValue) {
                    onCycleError?(error)
                }
            }
            state.beginCheck()
            fallbackRetryCheck = nil
        }
    }

    func cancelAutomaticCheck() {
        resolver.cancelAutomaticCheck()
        if let fallbackRetryCheck, fallbackRetryCheck != .updates {
            self.fallbackRetryCheck = nil
            state.beginCheck()
        }
    }

    func cancelCheck() {
        canceled = true
        isDeferringCheck = false
        deferredCheck = nil
        fallbackRetryCheck = nil
        state.beginCheck()
        resolver.cancelCheck()
    }

    func installUpdate() {
        installAndRelaunch?()
    }
}

enum UpdatePhase: Equatable {
    case idle, checking, available, downloading, extracting, readyToInstall, installing, upToDate, failed
}

nonisolated struct UpdateChangelogRelease: Codable, Equatable, Sendable {
    let version: String
    let notes: [String]
}

nonisolated struct UpdateReleaseInterval: Codable, Equatable, Sendable {
    nonisolated struct Key: Hashable, Sendable {
        let from: String
        let to: String

        init(from: String, to: String) {
            self.from = UpdateChangelogParser.normalizedVersion(from)
            self.to = UpdateChangelogParser.normalizedVersion(to)
        }
    }

    let from: String
    let to: String
    let commits: Int
    let days: Int
    let contributors: [String]

    var key: Key { Key(from: from, to: to) }
}

nonisolated struct UpdateChangelogContent: Codable, Equatable, Sendable {
    let releases: [UpdateChangelogRelease]
    let isTranslated: Bool
    let intervals: [UpdateReleaseInterval]

    init(releases: [UpdateChangelogRelease], isTranslated: Bool, intervals: [UpdateReleaseInterval] = []) {
        self.releases = releases
        self.isTranslated = isTranslated
        self.intervals = intervals
    }

    private enum CodingKeys: String, CodingKey {
        case releases, isTranslated, intervals
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        releases = try container.decode([UpdateChangelogRelease].self, forKey: .releases)
        isTranslated = try container.decode(Bool.self, forKey: .isTranslated)
        // Older per-language caches predate interval metadata; default cleanly instead of discarding them.
        intervals = try container.decodeIfPresent([UpdateReleaseInterval].self, forKey: .intervals) ?? []
    }
}

private nonisolated struct CachedUpdateChangelog: Codable, Sendable {
    let sourceDigest: String
    let content: UpdateChangelogContent
}

nonisolated enum UpdateReleaseIntervalsParser {
    static let maximumBytes = 512_000

    private struct RawDocument: Decodable {
        let intervals: [LossyInterval]
    }

    private struct LossyInterval: Decodable {
        let value: UpdateReleaseInterval?

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let rawFrom = try? container.decode(String.self, forKey: .from),
                let rawTo = try? container.decode(String.self, forKey: .to),
                let commits = try? container.decode(Int.self, forKey: .commits),
                let days = try? container.decode(Int.self, forKey: .days),
                let rawContributors = try? container.decode([String].self, forKey: .contributors)
            else {
                value = nil
                return
            }
            let from = UpdateChangelogParser.normalizedVersion(rawFrom)
            let to = UpdateChangelogParser.normalizedVersion(rawTo)
            guard !from.isEmpty, !to.isEmpty, from != to, commits >= 0, days >= 0 else {
                value = nil
                return
            }
            var seenContributors: Set<String> = []
            var contributors: [String] = []
            for entry in rawContributors {
                let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    .drop(while: { $0 == "@" }).description
                guard isValidGitHubLogin(trimmed) else { continue }
                let lower = trimmed.lowercased()
                if seenContributors.insert(lower).inserted {
                    contributors.append(trimmed)
                }
            }
            value = UpdateReleaseInterval(from: from, to: to, commits: commits, days: days, contributors: contributors)
        }

        private enum CodingKeys: String, CodingKey {
            case from, to, commits, days, contributors
        }
    }

    static func isValidGitHubLogin(_ login: String) -> Bool {
        let bytes = Array(login.utf8)
        guard (1 ... 39).contains(bytes.count) else { return false }
        func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
            (0x30 ... 0x39).contains(byte) || (0x41 ... 0x5A).contains(byte) || (0x61 ... 0x7A).contains(byte)
        }
        guard isASCIIAlphanumeric(bytes[0]), isASCIIAlphanumeric(bytes[bytes.count - 1]) else { return false }
        return bytes.allSatisfy { isASCIIAlphanumeric($0) || $0 == 0x2D }
    }

    static func parse(_ data: Data) -> [UpdateReleaseInterval]? {
        guard data.count <= maximumBytes,
            let document = try? JSONDecoder().decode(RawDocument.self, from: data)
        else { return nil }
        var seen: Set<UpdateReleaseInterval.Key> = []
        var result: [UpdateReleaseInterval] = []
        for entry in document.intervals {
            guard let interval = entry.value else { continue }
            if seen.insert(interval.key).inserted {
                result.append(interval)
            }
        }
        return result.isEmpty ? nil : result
    }

    /// Prefer entries from `overriding` while preserving `base` entries for keys absent in `overriding`.
    static func merge(base: [UpdateReleaseInterval], overriding: [UpdateReleaseInterval]) -> [UpdateReleaseInterval] {
        var seen: Set<UpdateReleaseInterval.Key> = []
        var merged: [UpdateReleaseInterval] = []
        for interval in overriding where seen.insert(interval.key).inserted {
            merged.append(
                UpdateReleaseInterval(
                    from: interval.key.from, to: interval.key.to,
                    commits: interval.commits, days: interval.days, contributors: interval.contributors))
        }
        for interval in base where seen.insert(interval.key).inserted {
            merged.append(
                UpdateReleaseInterval(
                    from: interval.key.from, to: interval.key.to,
                    commits: interval.commits, days: interval.days, contributors: interval.contributors))
        }
        return merged
    }

    fileprivate static func encode(_ intervals: [UpdateReleaseInterval]) -> Data? {
        struct Document: Encodable {
            let intervals: [UpdateReleaseInterval]
        }
        return try? JSONEncoder().encode(Document(intervals: intervals))
    }
}

nonisolated enum UpdateChangelogParser {
    static let maximumBytes = 1_000_000

    static func normalizedVersion(_ version: String) -> String {
        version.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" }).description
    }

    static func parse(_ data: Data) -> [UpdateChangelogRelease]? {
        guard data.count <= maximumBytes, let markdown = String(data: data, encoding: .utf8) else { return nil }
        var releases: [UpdateChangelogRelease] = []
        var version: String?
        var body: [Substring] = []

        func appendRelease() {
            guard let version else { return }
            let notes = parseNotes(body)
            body.removeAll(keepingCapacity: true)
            guard !notes.isEmpty else { return }
            releases.append(UpdateChangelogRelease(version: version, notes: notes))
        }

        for line in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("## ["), let closingBracket = line.firstIndex(of: "]") {
                appendRelease()
                let start = line.index(line.startIndex, offsetBy: 4)
                let heading = String(line[start ..< closingBracket])
                version = heading.caseInsensitiveCompare("unreleased") == .orderedSame || heading.isEmpty ? nil : heading
            } else if version != nil {
                body.append(line)
            }
        }
        appendRelease()
        return releases.isEmpty ? nil : releases
    }

    static func parseNotes(_ lines: [Substring]) -> [String] {
        var notes: [String] = []
        var inItem = false
        for line in lines {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") {
                inItem = false
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                notes.append(line.dropFirst(2).trimmingCharacters(in: .whitespaces))
                inItem = true
            } else if inItem {
                notes[notes.count - 1] += " " + line
            }
        }
        return notes
    }
}

@MainActor
final class UpdateChangelogService {
    static let shared = UpdateChangelogService()
    private nonisolated static let sources = [
        URL(string: "https://gitee.com/wzz6423/zshell/raw/main/CHANGELOG.md")!,
        URL(string: "https://raw.githubusercontent.com/wzz6423/zshell/main/CHANGELOG.md")!,
    ]
    private nonisolated static let intervalSources = [
        URL(string: "https://gitee.com/wzz6423/zshell/raw/main/mac/zshell/ReleaseIntervals.json")!,
        URL(string: "https://raw.githubusercontent.com/wzz6423/zshell/main/mac/zshell/ReleaseIntervals.json")!,
    ]

    private var tasks: [String: Task<UpdateChangelogContent, Error>] = [:]
    private var intervalTask: Task<[UpdateReleaseInterval], Never>?

    func load(languageIdentifier: String) async throws -> UpdateChangelogContent {
        if let task = tasks[languageIdentifier] { return try await task.value }

        let task = Task { try await Self.fetch(languageIdentifier: languageIdentifier) }
        tasks[languageIdentifier] = task
        defer { tasks[languageIdentifier] = nil }
        return try await task.value
    }

    func refreshIntervals() async -> [UpdateReleaseInterval] {
        if let intervalTask { return await intervalTask.value }
        let task = Task { await Self.fetchIntervals() }
        intervalTask = task
        defer { intervalTask = nil }
        return await task.value
    }

    nonisolated static func bundledIntervals(bundle: Bundle = .main) -> [UpdateReleaseInterval] {
        guard let url = bundle.url(forResource: "ReleaseIntervals", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return [] }
        return UpdateReleaseIntervalsParser.parse(data) ?? []
    }

    nonisolated static func localIntervals(bundle: Bundle = .main) -> [UpdateReleaseInterval] {
        UpdateReleaseIntervalsParser.merge(base: bundledIntervals(bundle: bundle), overriding: readIntervalCache())
    }

    @concurrent private static func fetch(languageIdentifier: String) async throws -> UpdateChangelogContent {
        let cached = readCache(languageIdentifier: languageIdentifier)
        let intervals = localIntervals()
        do {
            let (releases, data) = try await fetchMarkdown()
            let digest = SHA256.hash(data: data).description
            let isEnglish = languageIdentifier == "en"
            if let cached, cached.sourceDigest == digest, isEnglish || cached.content.isTranslated {
                return UpdateChangelogContent(
                    releases: cached.content.releases, isTranslated: cached.content.isTranslated, intervals: intervals)
            }
            let translated: [UpdateChangelogRelease]?
            if #available(macOS 26, *), !isEnglish {
                translated = try? await translate(releases, to: languageIdentifier)
            } else {
                translated = nil
            }
            // Keep per-language caches free of language-independent interval metadata.
            let stored = UpdateChangelogContent(releases: translated ?? releases, isTranslated: translated != nil)
            writeCache(CachedUpdateChangelog(sourceDigest: digest, content: stored), languageIdentifier: languageIdentifier)
            return UpdateChangelogContent(releases: stored.releases, isTranslated: stored.isTranslated, intervals: intervals)
        } catch {
            guard let cached else { throw error }
            return UpdateChangelogContent(
                releases: cached.content.releases, isTranslated: cached.content.isTranslated, intervals: intervals)
        }
    }

    @concurrent private static func fetchIntervals() async -> [UpdateReleaseInterval] {
        for url in intervalSources {
            var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 5)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let response = response as? HTTPURLResponse, (200 ..< 300).contains(response.statusCode),
                    let remote = UpdateReleaseIntervalsParser.parse(data)
                else { continue }
                writeIntervalCache(remote)
                return UpdateReleaseIntervalsParser.merge(base: bundledIntervals(), overriding: remote)
            } catch {
                continue
            }
        }
        return localIntervals()
    }

    @concurrent private static func fetchMarkdown() async throws -> ([UpdateChangelogRelease], Data) {
        var lastError: Error?
        for url in sources {
            var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 5)
            request.setValue("text/markdown, text/plain", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let response = response as? HTTPURLResponse, (200 ..< 300).contains(response.statusCode),
                    let releases = UpdateChangelogParser.parse(data)
                else { throw URLError(.cannotParseResponse) }
                return (releases, data)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.badServerResponse)
    }

    @available(macOS 26, *)
    @concurrent private static func translate(
        _ releases: [UpdateChangelogRelease], to languageIdentifier: String
    ) async throws -> [UpdateChangelogRelease]? {
        let source = Locale.Language(identifier: "en")
        let target = Locale.Language(identifier: languageIdentifier)
        let availability = LanguageAvailability()
        guard await availability.status(from: source, to: target) == .installed else { return nil }

        let session = TranslationSession(installedSource: source, target: target)
        try await session.prepareTranslation()

        struct Segment {
            let release: Int
            let note: Int
            let part: Int
            let sourceText: String
        }

        var notes = releases.map { release in
            release.notes.map { $0.components(separatedBy: "`") }
        }
        var segments: [Segment] = []
        for (releaseIndex, release) in notes.enumerated() {
            for (noteIndex, note) in release.enumerated() {
                for (partIndex, text) in note.enumerated() where partIndex.isMultiple(of: 2) && !text.isEmpty {
                    segments.append(Segment(release: releaseIndex, note: noteIndex, part: partIndex, sourceText: text))
                }
            }
        }

        for start in stride(from: 0, to: segments.count, by: 32) {
            let batch = Array(segments[start ..< min(start + 32, segments.count)])
            let requests = batch.map { TranslationSession.Request(sourceText: $0.sourceText) }
            let responses = try await session.translations(from: requests)
            guard responses.count == batch.count else { throw URLError(.cannotParseResponse) }
            for (segment, response) in zip(batch, responses) {
                notes[segment.release][segment.note][segment.part] = response.targetText
            }
        }

        return releases.enumerated().map { releaseIndex, release in
            let translatedNotes = notes[releaseIndex].map { parts in
                parts.enumerated().map { index, part in index.isMultiple(of: 2) ? part : "`\(part)`" }.joined()
            }
            return UpdateChangelogRelease(version: release.version, notes: translatedNotes)
        }
    }

    private nonisolated static func readCache(languageIdentifier: String) -> CachedUpdateChangelog? {
        guard let url = cacheURL(languageIdentifier: languageIdentifier),
            let data = try? Data(contentsOf: url), data.count <= 2_000_000
        else { return nil }
        return try? JSONDecoder().decode(CachedUpdateChangelog.self, from: data)
    }

    private nonisolated static func writeCache(_ cache: CachedUpdateChangelog, languageIdentifier: String) {
        guard let url = cacheURL(languageIdentifier: languageIdentifier),
            let data = try? JSONEncoder().encode(cache), data.count <= 2_000_000
        else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func cacheURL(languageIdentifier: String) -> URL? {
        guard let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
            let bundleIdentifier = Bundle.main.bundleIdentifier
        else { return nil }
        return cacheDirectory.appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("changelog-\(languageIdentifier).json")
    }

    private nonisolated static func readIntervalCache() -> [UpdateReleaseInterval] {
        guard let url = intervalCacheURL(),
            let data = try? Data(contentsOf: url), data.count <= UpdateReleaseIntervalsParser.maximumBytes
        else { return [] }
        return UpdateReleaseIntervalsParser.parse(data) ?? []
    }

    private nonisolated static func writeIntervalCache(_ intervals: [UpdateReleaseInterval]) {
        guard let url = intervalCacheURL(),
            let data = UpdateReleaseIntervalsParser.encode(intervals),
            data.count <= UpdateReleaseIntervalsParser.maximumBytes
        else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func intervalCacheURL() -> URL? {
        guard let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
            let bundleIdentifier = Bundle.main.bundleIdentifier
        else { return nil }
        return cacheDirectory.appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("release-intervals.json")
    }
}

@MainActor
final class UpdateUserDriver: SPUStandardUserDriver {
    var onChange: (() -> Void)?
    var onFocus: (() -> Void)?
    private let shouldSuppressUpdaterError: () -> Bool
    private(set) var phase = UpdatePhase.idle
    private(set) var downloadProgress: Double?
    private(set) var availableUpdateVersion: String?
    private(set) var releaseNotes: [String] = []
    private(set) var updateInformationURL: URL?
    private(set) var errorMessage: String?
    private var expectedLength: UInt64 = 0
    private var receivedLength: UInt64 = 0
    private var cancellation: (() -> Void)?
    private var updateReply: ((SPUUserUpdateChoice) -> Void)?
    private var retryTermination: (() -> Void)?
    private var currentUpdateCanBeSkipped = false

    var canPerformUpdateAction: Bool {
        (phase == .available && updateInformationURL != nil) || updateReply != nil || retryTermination != nil
    }
    var canCancelUpdate: Bool { cancellation != nil || (phase == .available && updateReply != nil) }
    var canSkipUpdate: Bool { phase == .available && currentUpdateCanBeSkipped && updateReply != nil }

    init(shouldSuppressUpdaterError: @escaping () -> Bool) {
        self.shouldSuppressUpdaterError = shouldSuppressUpdaterError
        super.init(hostBundle: .main, delegate: nil)
    }

    func setPhase(_ phase: UpdatePhase) {
        self.phase = phase
        downloadProgress = nil
        errorMessage = nil
        if phase == .upToDate {
            clearAvailableUpdate()
        }
        onChange?()
    }

    func foundUpdate(_ item: SUAppcastItem) {
        availableUpdateVersion = item.displayVersionString
        releaseNotes = Self.parseReleaseNotes(item.itemDescription, format: item.itemDescriptionFormat)
        updateInformationURL = item.isInformationOnlyUpdate ? item.infoURL : nil
        currentUpdateCanBeSkipped = !item.isCriticalUpdate || item.isMajorUpgrade
        setPhase(.available)
    }

    func fail(_ error: Error) {
        clearActions()
        setPhase(.failed)
        errorMessage = error.localizedDescription
        onChange?()
    }

    func performUpdateAction() {
        if phase == .available, let url = updateInformationURL {
            NSWorkspace.shared.open(url)
            let reply = updateReply
            clearActions()
            onChange?()
            reply?(.dismiss)
        } else if let reply = updateReply {
            clearActions()
            setPhase(phase == .available ? .downloading : .installing)
            reply(.install)
        } else if let retry = retryTermination {
            retry()
        }
    }

    func cancelUpdate() {
        let cancel = cancellation
        let reply = updateReply
        clearActions()
        setPhase(.idle)
        if let cancel { cancel() } else { reply?(.dismiss) }
    }

    func skipUpdate() {
        guard canSkipUpdate, let reply = updateReply else { return }
        clearActions()
        clearAvailableUpdate()
        setPhase(.idle)
        reply(.skip)
    }

    override func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        clearActions()
        self.cancellation = cancellation
        setPhase(.checking)
    }

    override func showUpdateFound(
        with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        clearActions()
        foundUpdate(appcastItem)
        updateReply = reply
        if state.stage == .downloaded || state.stage == .installing { phase = .readyToInstall }
        onChange?()
    }

    override func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        let encoding: String.Encoding
        if let charset = downloadData.textEncodingName {
            let converted = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            encoding =
                converted == kCFStringEncodingInvalidId
                ? .utf8 : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(converted))
        } else {
            encoding = .utf8
        }
        releaseNotes = Self.parseReleaseNotes(String(data: downloadData.data, encoding: encoding), format: downloadData.mimeType)
        onChange?()
    }

    override func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    override func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        clearActions()
        let nsError = error as NSError
        if nsError.domain == SUSparkleErrorDomain, nsError.code == Int(SUError.noUpdateError.rawValue) {
            reportNoUpdate(error)
        } else if shouldSuppressUpdaterError() {
            setPhase(.checking)
        } else {
            fail(error)
        }
        acknowledgement()
    }

    func reportNoUpdate(_ error: Error) {
        let reason = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
            .flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        switch reason {
        case .systemIsTooOld, .systemIsTooNew, .hardwareDoesNotSupportARM64:
            clearAvailableUpdate()
            fail(error)
        default:
            setPhase(.upToDate)
        }
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if !shouldSuppressUpdaterError() { fail(error) }
        acknowledgement()
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        clearActions()
        self.cancellation = cancellation
        expectedLength = 0
        receivedLength = 0
        setPhase(.downloading)
    }

    override func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        guard phase == .downloading else { return }
        expectedLength = expectedContentLength
        updateProgress()
    }

    override func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard phase == .downloading else { return }
        let addition = receivedLength.addingReportingOverflow(length)
        receivedLength = addition.overflow ? UInt64.max : addition.partialValue
        updateProgress()
    }

    override func showDownloadDidStartExtractingUpdate() {
        clearActions()
        setPhase(.extracting)
    }

    override func showExtractionReceivedProgress(_ progress: Double) {}

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        clearActions()
        updateReply = reply
        setPhase(.readyToInstall)
    }

    override func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        clearActions()
        if !applicationTerminated { retryTermination = retryTerminatingApplication }
        setPhase(.installing)
    }

    override func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        clearActions()
        availableUpdateVersion = nil
        setPhase(.upToDate)
        acknowledgement()
    }

    override func dismissUpdateInstallation() {
        clearActions()
        if phase == .installing {
            setPhase(.idle)
        } else {
            onChange?()
        }
    }

    override func showUpdateInFocus() { onFocus?() }

    #if DEBUG
        func previewUpdateCheck() {
            let check = Task { [weak self] in
                try await Task.sleep(for: .milliseconds(400))
                guard let self else { return }
                self.clearActions()
                self.availableUpdateVersion = "99.0.0"
                self.updateReply = { [weak self] choice in
                    if choice == .install {
                        self?.previewDownload()
                    } else {
                        self?.clearPreviewUpdate()
                    }
                }
                self.setPhase(.available)
            }
            showUserInitiatedUpdateCheck { check.cancel() }
        }

        private func previewDownload() {
            let download = Task { [weak self] in
                for _ in 0 ..< 20 {
                    try await Task.sleep(for: .milliseconds(100))
                    self?.showDownloadDidReceiveData(ofLength: 5)
                }
                self?.showDownloadDidStartExtractingUpdate()
                try await Task.sleep(for: .milliseconds(400))
                self?.showReady(toInstallAndRelaunch: { [weak self] choice in
                    guard choice == .install else { return }
                    Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                        self?.showUpdateInstalledAndRelaunched(false, acknowledgement: {})
                    }
                })
            }
            showDownloadInitiated { [weak self] in
                download.cancel()
                self?.clearPreviewUpdate()
            }
            showDownloadDidReceiveExpectedContentLength(100)
        }

        private func clearPreviewUpdate() {
            clearAvailableUpdate()
            onChange?()
        }
    #endif

    private func clearActions() {
        cancellation = nil
        updateReply = nil
        retryTermination = nil
    }

    private func clearAvailableUpdate() {
        availableUpdateVersion = nil
        releaseNotes = []
        updateInformationURL = nil
    }

    private func updateProgress() {
        let previousPercent = downloadProgress.map { ($0 * 100).rounded() }
        downloadProgress = expectedLength > 0 ? min(Double(receivedLength) / Double(expectedLength), 1) : nil
        if previousPercent != downloadProgress.map({ ($0 * 100).rounded() }) { onChange?() }
    }

    static func parseReleaseNotes(_ text: String?, format: String?) -> [String] {
        guard var text, text.utf8.count <= UpdateChangelogParser.maximumBytes else { return [] }
        let format = format?.lowercased().split(separator: ";").first.map(String.init) ?? "html"
        switch format {
        case "markdown", "text/markdown", "text/x-markdown":
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let notes = UpdateChangelogParser.parseNotes(lines)
            if !notes.isEmpty { return notes }
            return lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        case "plain-text", "text/plain": break
        case "html", "text/html":
            // Parse as inert text so remote release notes cannot load scripts or resources.
            text = text.replacingOccurrences(
                of: "(?is)<(script|style)\\b[^>]*>.*?</\\1\\s*>|<!--.*?-->", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "(?i)<(?:br|/p|/div|/li|/h[1-6])\\b[^>]*>", with: "\n", options: .regularExpression)
            text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            for (entity, replacement) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: entity, with: replacement)
            }
        default: return []
        }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// A single Sparkle instance owns updates for both direct and Homebrew installations.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private let updater: SPUUpdater
    private let feedDelegate: UpdateFeedDelegate
    private let userDriver: UpdateUserDriver
    private var pendingCheck: SPUUpdateCheck?
    private var updateActionAfterCheck: String?
    private var sessionObservation: AnyCancellable?
    private var preferenceObservations: Set<AnyCancellable> = []

    var lastUpdateCheckDate: Date? { updater.lastUpdateCheckDate }

    @Published private(set) var availableUpdateVersion: String?
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var isUpdating = false
    @Published private(set) var allowsAutomaticUpdates = false
    private(set) var hasPendingUpdateNotice = false
    #if DEBUG
        let isPreviewingUpdate = ProcessInfo.processInfo.environment["ZSHELL_DEBUG_UPDATE_PREVIEW"] == "1"
    #else
        let isPreviewingUpdate = false
    #endif
    private(set) var phase = UpdatePhase.idle
    private(set) var downloadProgress: Double?
    private(set) var releaseNotes: [String] = []
    private(set) var errorMessage: String?

    @Published var automaticallyInstallsUpdates = UserDefaults.standard.bool(forKey: "ZshellAutomaticallyInstallsUpdates") {
        didSet { UserDefaults.standard.set(automaticallyInstallsUpdates, forKey: "ZshellAutomaticallyInstallsUpdates") }
    }

    var updateActionTitle: String {
        switch phase {
        case .idle, .upToDate: String(localized: "Check for Updates")
        case .checking: String(localized: "Checking for Updates")
        case .available:
            userDriver.updateInformationURL != nil ? String(localized: "Learn More") : String(localized: "Download Update")
        case .downloading: String(localized: "Downloading Update")
        case .extracting: String(localized: "Preparing Update")
        case .readyToInstall: String(localized: "Restart and Install")
        case .installing:
            userDriver.canPerformUpdateAction || feedDelegate.installAndRelaunch != nil
                ? String(localized: "Restart and Install") : String(localized: "Installing Update")
        case .failed: String(localized: "Try Again")
        }
    }

    var canPerformUpdateAction: Bool {
        switch phase {
        case .available: userDriver.canPerformUpdateAction || canCheckForUpdates
        case .readyToInstall: userDriver.canPerformUpdateAction || feedDelegate.installAndRelaunch != nil || canCheckForUpdates
        case .installing: userDriver.canPerformUpdateAction || feedDelegate.installAndRelaunch != nil
        case .idle, .upToDate, .failed: canCheckForUpdates && !isUpdating
        default: false
        }
    }

    var canCancelUpdate: Bool {
        userDriver.canCancelUpdate || (phase == .checking && !updater.sessionInProgress)
    }
    var canSkipUpdate: Bool { userDriver.canSkipUpdate }

    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            if updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            }
            if !automaticallyChecksForUpdates {
                feedDelegate.cancelAutomaticCheck()
                if pendingCheck != .updates { pendingCheck = nil }
            }
        }
    }

    @Published var automaticallyDownloadsUpdates: Bool {
        didSet {
            // Sparkle reports false while checks are disabled without clearing the user's opt-in.
            if updater.automaticallyDownloadsUpdates != automaticallyDownloadsUpdates {
                updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
                automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
            }
        }
    }

    private init() {
        guard let configuration = UpdateFeedConfiguration(infoDictionary: Bundle.main.infoDictionary ?? [:]) else {
            preconditionFailure("Missing or invalid Sparkle update configuration")
        }
        let delegate = UpdateFeedDelegate(configuration: configuration)
        feedDelegate = delegate
        let driver = UpdateUserDriver { [weak delegate] in
            delegate?.shouldSuppressUpdaterError == true
        }
        userDriver = driver
        updater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: driver, delegate: delegate)
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.sessionInProgress).assign(to: &$isUpdating)
        updater.publisher(for: \.allowsAutomaticUpdates).assign(to: &$allowsAutomaticUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] value in
                guard let self, self.automaticallyChecksForUpdates != value else { return }
                self.automaticallyChecksForUpdates = value
            }
            .store(in: &preferenceObservations)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .sink { [weak self] value in
                guard let self, self.automaticallyDownloadsUpdates != value else { return }
                self.automaticallyDownloadsUpdates = value
            }
            .store(in: &preferenceObservations)

        delegate.shouldAutomaticallyInstall = { [weak self] in self?.automaticallyInstallsUpdates == true }
        delegate.onAvailableUpdateChanged = { [weak self] in self?.availableUpdateVersion = $0 }
        delegate.onUpdateFound = { [weak driver] in driver?.foundUpdate($0) }
        delegate.onUpdateNotFound = { [weak driver] in driver?.reportNoUpdate($0) }
        delegate.onPhaseChanged = { [weak driver] in driver?.setPhase($0) }
        delegate.onCycleError = { [weak driver] in driver?.fail($0) }
        driver.onChange = { [weak self] in self?.syncFromDriver() }
        driver.onFocus = { SettingsWindowController.shared.show(category: .updates) }
        delegate.onCheckRequested = { [weak self] check in
            guard let self else { return }
            if check == .updates { self.userDriver.setPhase(.checking) }
            if self.pendingCheck != .updates { self.pendingCheck = check }
            self.schedulePendingCheck()
        }
        sessionObservation = updater.publisher(for: \.sessionInProgress).sink { [weak self] in
            if !$0 { self?.schedulePendingCheck() }
        }

        // Debug must not schedule network checks or display real update prompts.
        #if DEBUG
            if isPreviewingUpdate { canCheckForUpdates = true }
            hasPendingUpdateNotice = ProcessInfo.processInfo.environment["ZSHELL_DEBUG_UPDATE_NOTICE"] == "1"
        #else
            // Existing installations only have Sparkle's preferences until we record the first build.
            let defaults = UserDefaults.standard
            let previouslyLaunched = defaults.bool(forKey: "SUHasLaunchedBefore") || defaults.object(forKey: "SULastCheckTime") != nil
            do {
                try updater.start()
                if automaticallyChecksForUpdates {
                    updater.checkForUpdatesInBackground()
                }
            } catch {
                driver.fail(error)
            }
            recordLaunch(previouslyLaunched: previouslyLaunched)
        #endif
    }

    func showAvailableUpdate() {
        SettingsWindowController.shared.show(category: .updates)
    }

    func consumeUpdateNotice() -> Bool {
        guard hasPendingUpdateNotice else { return false }
        hasPendingUpdateNotice = false
        return true
    }

    func checkForUpdates() {
        showAvailableUpdate()
        #if DEBUG
            guard isPreviewingUpdate, !isUpdating else { return }
            userDriver.previewUpdateCheck()
        #else
            guard !updater.sessionInProgress else { return }
            userDriver.setPhase(.checking)
            pendingCheck = .updates
            schedulePendingCheck()
        #endif
    }

    func performUpdateAction() {
        guard canPerformUpdateAction else { return }
        if userDriver.canPerformUpdateAction {
            userDriver.performUpdateAction()
        } else if feedDelegate.installAndRelaunch != nil {
            userDriver.setPhase(.installing)
            feedDelegate.installUpdate()
        } else {
            if phase == .available || phase == .readyToInstall { updateActionAfterCheck = availableUpdateVersion }
            checkForUpdates()
        }
    }

    func cancelUpdate() {
        guard canCancelUpdate else { return }
        updateActionAfterCheck = nil
        pendingCheck = nil
        feedDelegate.cancelCheck()
        userDriver.cancelUpdate()
    }

    func skipUpdate() {
        userDriver.skipUpdate()
    }

    private func syncFromDriver() {
        // Sparkle can change the available actions without changing the phase.
        objectWillChange.send()
        phase = userDriver.phase
        downloadProgress = userDriver.downloadProgress
        if availableUpdateVersion != userDriver.availableUpdateVersion { availableUpdateVersion = userDriver.availableUpdateVersion }
        releaseNotes = userDriver.releaseNotes
        errorMessage = userDriver.errorMessage
        #if DEBUG
            if isPreviewingUpdate {
                let isPreviewInProgress = phase != .idle && phase != .upToDate
                if isUpdating != isPreviewInProgress { isUpdating = isPreviewInProgress }
            }
        #endif
        if let requestedVersion = updateActionAfterCheck {
            if (phase == .available || phase == .readyToInstall), userDriver.canPerformUpdateAction {
                updateActionAfterCheck = nil
                guard availableUpdateVersion == requestedVersion else { return }
                userDriver.performUpdateAction()
            } else if phase == .upToDate || phase == .failed {
                updateActionAfterCheck = nil
            }
        }
    }

    private func recordLaunch(previouslyLaunched: Bool) {
        let key = "zshell.lastLaunchedBuild"
        guard let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return }
        let previousBuild = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(currentBuild, forKey: key)
        let upgraded = previousBuild.map { currentBuild.compare($0, options: .numeric) == .orderedDescending }
        hasPendingUpdateNotice = upgraded ?? previouslyLaunched
    }

    private func schedulePendingCheck() {
        // Sparkle also opens a short session while rescheduling its timer after a cycle.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.updater.sessionInProgress, self.updater.canCheckForUpdates,
                let check = self.pendingCheck
            else { return }
            self.pendingCheck = nil
            guard check == .updates || self.automaticallyChecksForUpdates else { return }
            self.retryCheck(check)
        }
    }

    private func retryCheck(_ check: SPUUpdateCheck) {
        switch check {
        case .updates: updater.checkForUpdates()
        case .updatesInBackground: updater.checkForUpdatesInBackground()
        case .updateInformation: updater.checkForUpdateInformation()
        @unknown default: updater.checkForUpdatesInBackground()
        }
    }
}
