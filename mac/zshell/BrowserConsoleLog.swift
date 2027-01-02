//
//  BrowserConsoleLog.swift
//  zshell
//

import AppKit
import Combine
import WebKit

/// One bounded console message or runtime page error captured from a browser pane's main frame.
struct BrowserConsoleEntry: Identifiable, Equatable, Sendable {
    enum Level: String, CaseIterable, Sendable {
        case log, info, warn, error, debug

        var label: String {
            switch self {
            case .log: String(localized: "Log")
            case .info: String(localized: "Info")
            case .warn: String(localized: "Warning")
            case .error: String(localized: "Error")
            case .debug: String(localized: "Debug")
            }
        }

        var symbolName: String {
            switch self {
            case .error: "xmark.octagon.fill"
            case .warn: "exclamationmark.triangle.fill"
            case .info: "info.circle.fill"
            case .debug: "ladybug.fill"
            case .log: "text.bubble"
            }
        }

        var tintColor: NSColor {
            switch self {
            case .error: .systemRed
            case .warn: .systemOrange
            case .info: .systemBlue
            case .debug: .secondaryLabelColor
            case .log: .tertiaryLabelColor
            }
        }

        var markdownTag: String {
            rawValue.uppercased()
        }
    }

    let id: UInt64
    let level: Level
    let message: String
    let source: String?
    let line: Int?
    let column: Int?
    let timestamp: Date

    var locationText: String? {
        guard let source, !source.isEmpty else { return nil }
        switch (line, column) {
        case (let line?, let column?): return "\(source):\(line):\(column)"
        case (let line?, nil): return "\(source):\(line)"
        case (nil, _): return source
        }
    }
}

/// Weak wrapper so `WKUserContentController` never retains `BrowserTab` or its web view.
final class BrowserConsoleMessageBridge: NSObject, WKScriptMessageHandler {
    weak var browser: BrowserTab?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.frameInfo.isMainFrame, let browser, !browser.isClosed else { return }
        browser.consoleLog.ingest(messageBody: message.body) { browser.displayed($0) }
    }
}

/// Bounded ring buffer storing console messages and uncaught errors for one browser pane.
@MainActor
final class BrowserConsoleLog: ObservableObject {
    enum Filter: Int, CaseIterable, Sendable {
        case all = 0
        case warnings = 1
        case errors = 2

        var title: String {
            switch self {
            case .all: String(localized: "All")
            case .warnings: String(localized: "Warnings")
            case .errors: String(localized: "Errors")
            }
        }

        func matches(_ entry: BrowserConsoleEntry) -> Bool {
            switch self {
            case .all: true
            case .warnings: entry.level == .warn
            case .errors: entry.level == .error
            }
        }
    }

    static let messageName = "zshellConsoleLog"
    static let maximumEntries = 200
    static let maximumMessageBytes = 2_048
    static let maximumSourceBytes = 512
    static let maximumFormattedBytes = 65_536

    @Published private(set) var entries: [BrowserConsoleEntry] = []
    @Published private(set) var droppedCount: Int = 0
    @Published private(set) var errorCount: Int = 0
    @Published private(set) var warningCount: Int = 0

    private var nextID: UInt64 = 1

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Captures main-frame console output, runtime errors, and unhandled rejections
    /// without throwing into page code or walking unbounded object graphs.
    static let captureScript = #"""
        (() => {
          const installedKey = "__zshellConsoleCaptureInstalled";
          try {
            if (window[installedKey]) return;
            Object.defineProperty(window, installedKey, {
              value: true,
              configurable: false,
              enumerable: false,
              writable: false,
            });
          } catch (_) {
            if (window[installedKey]) return;
            window[installedKey] = true;
          }

          const MAX_ITEMS = 32;
          const MAX_DEPTH = 4;
          const MAX_NODES = 128;
          const MAX_TOTAL_CHARS = 2048;

          const post = (payload) => {
            try {
              const handler =
                window.webkit &&
                window.webkit.messageHandlers &&
                window.webkit.messageHandlers.zshellConsoleLog;
              if (handler && typeof handler.postMessage === "function") {
                handler.postMessage(payload);
              }
            } catch (_) {}
          };

          const truncate = (text, maxChars) => {
            const value = String(text);
            if (value.length <= maxChars) return value;
            return value.slice(0, Math.max(0, maxChars - 3)) + "...";
          };

          const parseStackFrame = (stack, skipLines) => {
            if (typeof stack !== "string" || !stack) return null;
            const lines = stack.split("\n");
            for (let i = skipLines; i < lines.length; i += 1) {
              const raw = lines[i].trim();
              if (!raw || raw.includes("__zshellConsoleWrapper")) continue;
              const match = raw.match(/(?:@|\()?(https?:\/\/[^\s)]+|file:\/\/[^\s)]+|about:[^\s):]+|data:[^\s):]+):(\d+):(\d+)\)?$/);
              if (match) {
                return {
                  source: truncate(match[1], 512),
                  line: Number(match[2]),
                  column: Number(match[3]),
                };
              }
            }
            return null;
          };

          const formatError = (error) => {
            try {
              const name = error.name ? String(error.name) : "Error";
              const message = error.message ? String(error.message) : "";
              const header = message ? `${name}: ${message}` : name;
              if (typeof error.stack === "string" && error.stack.trim()) {
                const stack = error.stack.trim();
                // JavaScriptCore stacks omit the error header line, unlike V8.
                return stack.startsWith(header) ? stack : `${header}\n${stack}`;
              }
              return header;
            } catch (_) {
              return "[Error]";
            }
          };

          const formatValue = (value, topLevel, state, depth) => {
            if (state.chars >= MAX_TOTAL_CHARS) return "...";
            if (value === null) return "null";
            if (value === undefined) return "undefined";
            const kind = typeof value;
            if (kind === "string") {
              return topLevel ? truncate(value, MAX_TOTAL_CHARS) : JSON.stringify(truncate(value, 512));
            }
            if (kind === "number" || kind === "boolean") return String(value);
            if (kind === "bigint") return `${value}n`;
            if (kind === "symbol") return String(value);
            if (kind === "function") return `[Function: ${value.name || "anonymous"}]`;
            if (kind !== "object") return String(value);

            if (value instanceof Error) return truncate(formatError(value), MAX_TOTAL_CHARS);
            if (value instanceof Date) return Number.isNaN(value.getTime()) ? "Invalid Date" : value.toISOString();
            if (value instanceof RegExp) return String(value);
            if (typeof URL !== "undefined" && value instanceof URL) return value.href;
            if (typeof Node !== "undefined" && value instanceof Node) {
              const tag = value.nodeName ? value.nodeName.toLowerCase() : "node";
              const id = value.id ? `#${value.id}` : "";
              const cls = typeof value.className === "string" && value.className.trim()
                ? "." + value.className.trim().split(/\s+/).slice(0, 3).join(".")
                : "";
              return `<${tag}${id}${cls}>`;
            }

            if (state.seen.has(value)) return "[Circular]";
            if (depth >= MAX_DEPTH || state.nodes >= MAX_NODES) return "[Object]";
            state.nodes += 1;
            state.seen.add(value);
            try {
              if (Array.isArray(value)) {
                const limit = Math.min(value.length, MAX_ITEMS);
                const parts = [];
                for (let i = 0; i < limit; i += 1) {
                  let item;
                  try { item = formatValue(value[i], false, state, depth + 1); }
                  catch (_) { item = "[Thrown]"; }
                  parts.push(item);
                  state.chars += item.length + 2;
                  if (state.chars >= MAX_TOTAL_CHARS) break;
                }
                if (value.length > limit) parts.push(`... ${value.length - limit} more`);
                return `[${parts.join(", ")}]`;
              }
              if (typeof Map !== "undefined" && value instanceof Map) {
                const parts = [];
                let count = 0;
                for (const [k, v] of value.entries()) {
                  if (count >= MAX_ITEMS || state.chars >= MAX_TOTAL_CHARS) break;
                  const entry = `${formatValue(k, false, state, depth + 1)} => ${formatValue(v, false, state, depth + 1)}`;
                  parts.push(entry);
                  state.chars += entry.length + 2;
                  count += 1;
                }
                if (value.size > count) parts.push(`... ${value.size - count} more`);
                return `Map(${value.size}) { ${parts.join(", ")} }`;
              }
              if (typeof Set !== "undefined" && value instanceof Set) {
                const parts = [];
                let count = 0;
                for (const item of value.values()) {
                  if (count >= MAX_ITEMS || state.chars >= MAX_TOTAL_CHARS) break;
                  const formatted = formatValue(item, false, state, depth + 1);
                  parts.push(formatted);
                  state.chars += formatted.length + 2;
                  count += 1;
                }
                if (value.size > count) parts.push(`... ${value.size - count} more`);
                return `Set(${value.size}) { ${parts.join(", ")} }`;
              }

              let keys = [];
              try { keys = Object.keys(value); } catch (_) { return "[Uninspectable]"; }
              const limit = Math.min(keys.length, MAX_ITEMS);
              const parts = [];
              for (let i = 0; i < limit; i += 1) {
                const key = keys[i];
                let formatted;
                try { formatted = formatValue(value[key], false, state, depth + 1); }
                catch (_) { formatted = "[Thrown]"; }
                const pair = `${key}: ${formatted}`;
                parts.push(pair);
                state.chars += pair.length + 2;
                if (state.chars >= MAX_TOTAL_CHARS) break;
              }
              if (keys.length > limit) parts.push(`... ${keys.length - limit} more`);
              return `{ ${parts.join(", ")} }`;
            } catch (_) {
              return "[Uninspectable]";
            } finally {
              state.seen.delete(value);
            }
          };

          const formatArgs = (args) => {
            const state = { seen: new Set(), nodes: 0, chars: 0 };
            const limit = Math.min(args.length, MAX_ITEMS);
            const parts = [];
            for (let i = 0; i < limit; i += 1) {
              const part = formatValue(args[i], true, state, 0);
              parts.push(part);
              state.chars += part.length + 1;
              if (state.chars >= MAX_TOTAL_CHARS) break;
            }
            if (args.length > limit) parts.push(`... ${args.length - limit} more`);
            return truncate(parts.join(" "), MAX_TOTAL_CHARS);
          };

          const levels = ["log", "info", "warn", "error", "debug"];
          for (const level of levels) {
            try {
              const original = typeof console[level] === "function" ? console[level] : null;
              if (!original) continue;
              console[level] = function __zshellConsoleWrapper(...args) {
                try {
                  const message = formatArgs(args);
                  const loc = parseStackFrame(new Error().stack, 0) || {};
                  const payload = { level, message };
                  if (loc.source) payload.source = loc.source;
                  if (typeof loc.line === "number" && loc.line > 0) payload.line = loc.line;
                  if (typeof loc.column === "number" && loc.column > 0) payload.column = loc.column;
                  post(payload);
                } catch (_) {}
                return original.apply(this, args);
              };
            } catch (_) {}
          }

          window.addEventListener("error", (event) => {
            try {
              if (event && (event.error || event.message)) {
                const message = event.error
                  ? truncate(formatValue(event.error, true, { seen: new Set(), nodes: 0, chars: 0 }, 0), MAX_TOTAL_CHARS)
                  : truncate(String(event.message), MAX_TOTAL_CHARS);
                const payload = { level: "error", message };
                if (typeof event.filename === "string" && event.filename) {
                  payload.source = truncate(event.filename, 512);
                }
                if (typeof event.lineno === "number" && event.lineno > 0) payload.line = event.lineno;
                if (typeof event.colno === "number" && event.colno > 0) payload.column = event.colno;
                post(payload);
              } else if (event && event.target && event.target !== window) {
                const target = event.target;
                const tag = target.tagName ? String(target.tagName).toLowerCase() : "resource";
                const resource = target.src || target.href || "";
                if (resource) {
                  post({
                    level: "error",
                    message: truncate(`Failed to load <${tag}>: ${resource}`, MAX_TOTAL_CHARS),
                    source: truncate(String(resource), 512),
                  });
                }
              }
            } catch (_) {}
          }, true);

          window.addEventListener("unhandledrejection", (event) => {
            try {
              const reason = event ? event.reason : undefined;
              const formatted = formatValue(reason, true, { seen: new Set(), nodes: 0, chars: 0 }, 0);
              const payload = {
                level: "error",
                message: truncate(`Unhandled promise rejection: ${formatted}`, MAX_TOTAL_CHARS),
              };
              const loc = reason && typeof reason.stack === "string" ? parseStackFrame(reason.stack, 0) : null;
              if (loc) {
                payload.source = loc.source;
                if (loc.line > 0) payload.line = loc.line;
                if (loc.column > 0) payload.column = loc.column;
              }
              post(payload);
            } catch (_) {}
          });
        })();
        """#

    func ingest(messageBody: Any, displayURL: (URL) -> URL = { $0 }) {
        guard let dict = messageBody as? [String: Any],
            let levelRaw = (dict["level"] as? String)?.lowercased(),
            let level = BrowserConsoleEntry.Level(rawValue: levelRaw),
            let rawMessage = dict["message"] as? String
        else { return }

        let cleanedMessage = Self.sanitizeMessage(rawMessage)
        let source = Self.sanitizeSource(dict["source"] as? String, displayURL: displayURL)
        let line = Self.positiveInteger(dict["line"])
        let column = Self.positiveInteger(dict["column"])

        append(level: level, message: cleanedMessage, source: source, line: line, column: column)
    }

    func append(
        level: BrowserConsoleEntry.Level,
        message: String,
        source: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        timestamp: Date = Date()
    ) {
        let boundedMessage = Self.truncateUTF8(message, maxBytes: Self.maximumMessageBytes)
        let boundedSource = source.flatMap { value -> String? in
            let truncated = Self.truncateUTF8(value, maxBytes: Self.maximumSourceBytes)
            return truncated.isEmpty ? nil : truncated
        }
        let entry = BrowserConsoleEntry(
            id: nextID,
            level: level,
            message: boundedMessage,
            source: boundedSource,
            line: line.flatMap { $0 > 0 ? $0 : nil },
            column: column.flatMap { $0 > 0 ? $0 : nil },
            timestamp: timestamp
        )
        nextID &+= 1

        if entries.count >= Self.maximumEntries {
            let evicted = entries.removeFirst()
            if evicted.level == .error { errorCount = max(0, errorCount - 1) }
            if evicted.level == .warn { warningCount = max(0, warningCount - 1) }
            droppedCount += 1
        }
        entries.append(entry)
        if entry.level == .error { errorCount += 1 }
        if entry.level == .warn { warningCount += 1 }
    }

    func entries(matching filter: Filter) -> [BrowserConsoleEntry] {
        guard filter != .all else { return entries }
        return entries.filter { filter.matches($0) }
    }

    func entries(level levelName: String, limit: Int) -> [BrowserConsoleEntry] {
        let boundedLimit = max(1, min(Self.maximumEntries, limit))
        let filtered: [BrowserConsoleEntry]
        if levelName == "all" {
            filtered = entries
        } else if let level = BrowserConsoleEntry.Level(rawValue: levelName) {
            filtered = entries.filter { $0.level == level }
        } else {
            return []
        }
        return Array(filtered.suffix(boundedLimit))
    }

    func clear() {
        guard !entries.isEmpty || droppedCount != 0 || errorCount != 0 || warningCount != 0 else { return }
        entries.removeAll()
        droppedCount = 0
        errorCount = 0
        warningCount = 0
    }

    func formattedMarkdown(
        filter: Filter = .all,
        pageURL: URL?,
        pageTitle: String? = nil,
        displayURL: (URL) -> URL = { $0 }
    ) -> String {
        let selected = entries(matching: filter)
        guard !selected.isEmpty else { return "" }

        let resolvedURL: String? = pageURL.flatMap { url in
            guard url.absoluteString != "about:blank", url.scheme != nil else { return nil }
            return BrowserPickedElement.inlineSanitized(displayURL(url).absoluteString, maxCharacters: 500)
        }
        let resolvedTitle = BrowserPickedElement.inlineSanitized(pageTitle, maxCharacters: 320)

        var headerLines: [String] = ["### Browser Console"]
        if let pageLine = BrowserPickedElement.pageDescription(title: resolvedTitle, url: resolvedURL) {
            headerLines.append("- Page: \(pageLine)")
        }
        if filter != .all {
            headerLines.append("- Filter: \(filter.title)")
        }

        let formattedLines = selected.map { entry -> String in
            let timestamp = Self.timestampFormatter.string(from: entry.timestamp)
            let location = entry.locationText.map { " (`\(Self.escapeInlineCode($0))`)" } ?? ""
            let body = entry.message.replacingOccurrences(of: "\n", with: "\n  ")
            return "- [\(entry.level.markdownTag)] \(body)\(location) — \(timestamp)"
        }

        // Preserve the newest entries when the log exceeds the Markdown budget.
        var kept: [String] = []
        let summaryReserve = 160
        let headerBytes = headerLines.joined(separator: "\n").utf8.count + 2
        let budget = max(0, Self.maximumFormattedBytes - headerBytes - summaryReserve)
        var usedBytes = 0
        for line in formattedLines.reversed() {
            let lineBytes = line.utf8.count + 1
            if !kept.isEmpty && usedBytes + lineBytes > budget { break }
            if kept.isEmpty && lineBytes > budget {
                kept.append(Self.truncateUTF8(line, maxBytes: max(16, budget)))
                break
            }
            kept.append(line)
            usedBytes += lineBytes
        }
        kept.reverse()

        let omittedCount = selected.count - kept.count
        var summary = "- Summary: \(errorCount) errors, \(warningCount) warnings (\(kept.count) shown"
        if droppedCount > 0 { summary += ", \(droppedCount) dropped" }
        if omittedCount > 0 { summary += ", \(omittedCount) omitted" }
        summary += ")"
        headerLines.append(summary)

        let markdown = headerLines.joined(separator: "\n") + "\n\n" + kept.joined(separator: "\n")
        return Self.truncateUTF8(markdown, maxBytes: Self.maximumFormattedBytes)
    }

    func draftSource(
        filter: Filter,
        pageTitle: String?,
        pageURL: URL?,
        displayURL: (URL) -> URL = { $0 }
    ) -> AgentContextDraft.Source {
        let resolvedURL: String? = pageURL.flatMap { url in
            guard url.absoluteString != "about:blank", url.scheme != nil else { return nil }
            return BrowserPickedElement.inlineSanitized(displayURL(url).absoluteString, maxCharacters: 500)
        }
        let resolvedTitle = BrowserPickedElement.inlineSanitized(pageTitle, maxCharacters: 320)
        let title = filter == .all ? (resolvedTitle ?? AppCommand.browserConsole.title) : filter.title
        return AgentContextDraft.Source(kind: .browserConsole, title: title, command: resolvedURL)
    }

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting any character or scalar.
    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        let suffix = "..."
        guard maxBytes >= suffix.utf8.count else {
            var bytes = 0
            var output = ""
            for scalar in text.unicodeScalars {
                let count = scalar.utf8.count
                if bytes + count > maxBytes { break }
                output.unicodeScalars.append(scalar)
                bytes += count
            }
            return output
        }
        let limit = maxBytes - suffix.utf8.count
        var result = ""
        var bytes = 0
        for character in text {
            let count = character.utf8.count
            if bytes + count > limit { break }
            result.append(character)
            bytes += count
        }
        if result.isEmpty {
            // Single oversized grapheme cluster: keep as many complete scalars as fit.
            for scalar in text.unicodeScalars {
                let count = scalar.utf8.count
                if bytes + count > limit { break }
                result.unicodeScalars.append(scalar)
                bytes += count
            }
        }
        return result + suffix
    }

    private static func sanitizeMessage(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        for scalar in normalized.unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                scalars.append(scalar)
            } else if scalar.properties.generalCategory == .control {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        return truncateUTF8(String(scalars), maxBytes: maximumMessageBytes)
    }

    private static func sanitizeSource(_ raw: String?, displayURL: (URL) -> URL) -> String? {
        guard let cleaned = BrowserPickedElement.inlineSanitized(raw, maxCharacters: maximumSourceBytes) else { return nil }
        if let parsed = URL(string: cleaned),
            let scheme = parsed.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        {
            let displayed = displayURL(parsed).absoluteString
            return truncateUTF8(displayed, maxBytes: maximumSourceBytes)
        }
        return truncateUTF8(cleaned, maxBytes: maximumSourceBytes)
    }

    private static func positiveInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 1, double <= Double(Int.max), double.rounded() == double else { return nil }
        return Int(double)
    }

    private static func escapeInlineCode(_ text: String) -> String {
        text.replacingOccurrences(of: "`", with: "'")
    }
}

/// Pure AppKit popover displaying captured browser console messages and page errors.
@MainActor
final class BrowserConsolePopoverController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSPopoverDelegate {
    let popover = NSPopover()
    weak var browser: BrowserTab?
    weak var manager: TerminalManager?
    var pasteboard: NSPasteboard = .general
    var onFocusRequested: (() -> Void)?

    let filterControl = NSSegmentedControl(labels: ["", "", ""], trackingMode: .selectOne, target: nil, action: nil)
    let tableView = NSTableView()
    let scrollView = SidebarListScrollView()
    let emptyStateLabel = NSTextField(labelWithString: "")
    let copyButton = NSButton(title: "", target: nil, action: nil)
    let addToDraftButton = NSButton(title: "", target: nil, action: nil)
    let clearButton = NSButton(title: "", target: nil, action: nil)

    private let titleLabel = NSTextField(labelWithString: "")
    private let droppedLabel = NSTextField(labelWithString: "")
    private let headerDivider = NSBox()
    private let footerDivider = NSBox()
    private let emptyStateView = NSStackView()
    private let emptyIconView = NSImageView()
    private let contentColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("consoleEntry"))

    private(set) var currentFilter: BrowserConsoleLog.Filter = .all
    private(set) var filteredEntries: [BrowserConsoleEntry] = []
    private var observations: [AnyCancellable] = []
    private var reloadScheduled = false
    private var lastTableWidth: CGFloat = 0
    // Keyed by monotonic BrowserConsoleEntry.id and invalidated whenever rounded column width changes.
    private var cachedRowHeights: [UInt64: CGFloat] = [:]
    private var cachedHeightWidth: Int = 0
    private(set) var rowHeightMeasurementCount = 0
    private(set) var tableReloadCount = 0

    var isShown: Bool { popover.isShown }
    var visibleEntriesCount: Int { filteredEntries.count }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    init(browser: BrowserTab, manager: TerminalManager? = nil) {
        self.browser = browser
        self.manager = manager
        super.init(nibName: nil, bundle: nil)
        popover.contentViewController = self
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 480, height: 340)
        popover.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        popover.delegate = nil
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 340))
        root.wantsLayer = true
        view = root

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        filterControl.segmentCount = BrowserConsoleLog.Filter.allCases.count
        filterControl.segmentStyle = .rounded
        filterControl.controlSize = .small
        filterControl.selectedSegment = currentFilter.rawValue
        filterControl.target = self
        filterControl.action = #selector(filterChanged(_:))

        headerDivider.boxType = .separator
        footerDivider.boxType = .separator

        contentColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(contentColumn)
        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = false
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        emptyIconView.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
        emptyIconView.contentTintColor = .tertiaryLabelColor
        emptyIconView.symbolConfiguration = .init(pointSize: 22, weight: .light)
        emptyStateLabel.font = .systemFont(ofSize: 12)
        emptyStateLabel.textColor = .secondaryLabelColor
        emptyStateLabel.alignment = .center
        emptyStateView.orientation = .vertical
        emptyStateView.spacing = 6
        emptyStateView.alignment = .centerX
        emptyStateView.addArrangedSubview(emptyIconView)
        emptyStateView.addArrangedSubview(emptyStateLabel)

        droppedLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        droppedLabel.textColor = .tertiaryLabelColor
        droppedLabel.lineBreakMode = .byTruncatingTail

        for (button, action) in [
            (clearButton, #selector(clearAction(_:))),
            (copyButton, #selector(copyAction(_:))),
            (addToDraftButton, #selector(addToDraftAction(_:))),
        ] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.target = self
            button.action = action
        }

        let buttonStack = NSStackView(views: [clearButton, copyButton, addToDraftButton])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 6
        buttonStack.setHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [titleLabel, NSView(), filterControl])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)

        let footer = NSStackView(views: [droppedLabel, NSView(), buttonStack])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)

        for subview in [header, headerDivider, scrollView, emptyStateView, footerDivider, footer] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            headerDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor, constant: 24),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -24),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        bindObservations()
        refreshLocalization()
        reloadData()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = max(120, scrollView.contentSize.width)
        if abs(width - lastTableWidth) > 1 {
            lastTableWidth = width
            contentColumn.width = width
            cachedRowHeights.removeAll()
            if popover.isShown {
                performTableReload()
            }
        }
    }

    func toggle(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge = .minY) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard AppSettings.shared.isCommandEnabled(.browserConsole), positioningView.window != nil else { return }
        _ = view
        refreshLocalization()
        reloadData()
        popover.show(relativeTo: positioningRect, of: positioningView, preferredEdge: preferredEdge)
    }

    func dismiss() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func setFilter(_ filter: BrowserConsoleLog.Filter) {
        currentFilter = filter
        filterControl.selectedSegment = filter.rawValue
        reloadData()
    }

    @discardableResult
    func copyFiltered() -> Bool {
        guard let browser, !filteredEntries.isEmpty else { return false }
        let markdown = browser.consoleLog.formattedMarkdown(
            filter: currentFilter,
            pageURL: browser.webView.url,
            pageTitle: browser.title,
            displayURL: { browser.displayed($0) }
        )
        guard !markdown.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(markdown, forType: .string)
    }

    @discardableResult
    func addFilteredToAgentDraft() -> Bool {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let browser, !browser.isClosed, !filteredEntries.isEmpty,
            let owner = resolvedDraftOwner(for: browser)
        else { return false }
        let markdown = browser.consoleLog.formattedMarkdown(
            filter: currentFilter,
            pageURL: browser.webView.url,
            pageTitle: browser.title,
            displayURL: { browser.displayed($0) }
        )
        guard !markdown.isEmpty else { return false }
        let source = browser.consoleLog.draftSource(
            filter: currentFilter,
            pageTitle: browser.title,
            pageURL: browser.webView.url,
            displayURL: { browser.displayed($0) }
        )
        dismiss()
        return AgentContextDraftController.shared.append(markdown, source: source, for: owner.project, manager: owner.manager)
    }

    func clearLog() {
        browser?.consoleLog.clear()
        reloadData()
    }

    func refreshLocalization() {
        titleLabel.stringValue = AppCommand.browserConsole.title
        for filter in BrowserConsoleLog.Filter.allCases {
            filterControl.setLabel(filter.title, forSegment: filter.rawValue)
        }
        filterControl.setAccessibilityLabel(AppCommand.browserConsole.title)
        copyButton.title = String(localized: "Copy")
        copyButton.toolTip = copyButton.title
        addToDraftButton.title = String(localized: "Add to Agent Draft")
        addToDraftButton.toolTip = addToDraftButton.title
        clearButton.title = String(localized: "Clear")
        clearButton.toolTip = clearButton.title
        updateStatusAndButtons()
        // Closed popovers always refresh and reload on reopen (popoverWillShow / toggle).
        if popover.isShown {
            performTableReload()
        }
    }

    func reloadData() {
        guard let browser else {
            filteredEntries = []
            cachedRowHeights.removeAll()
            performTableReload()
            updateStatusAndButtons()
            return
        }
        filteredEntries = browser.consoleLog.entries(matching: currentFilter)
        if browser.consoleLog.entries.isEmpty {
            cachedRowHeights.removeAll()
        } else if cachedRowHeights.count > BrowserConsoleLog.maximumEntries * 2 {
            pruneRowHeightCache()
        }
        performTableReload()
        updateStatusAndButtons()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredEntries.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard filteredEntries.indices.contains(row) else { return 44 }
        let entry = filteredEntries[row]
        let width = max(140, contentColumn.width - 24)
        let widthKey = Int(width.rounded())
        if cachedHeightWidth != widthKey {
            cachedRowHeights.removeAll()
            cachedHeightWidth = widthKey
        }
        if let cached = cachedRowHeights[entry.id] {
            return cached
        }
        rowHeightMeasurementCount += 1
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let textRect = (entry.message as NSString).boundingRect(
            with: NSSize(width: width, height: 320),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let height = min(340, max(44, ceil(textRect.height) + 30))
        cachedRowHeights[entry.id] = height
        if cachedRowHeights.count > BrowserConsoleLog.maximumEntries * 2 {
            pruneRowHeightCache()
        }
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredEntries.indices.contains(row) else { return nil }
        let entry = filteredEntries[row]
        let identifier = NSUserInterfaceItemIdentifier("BrowserConsoleRowView")
        let cell =
            (tableView.makeView(withIdentifier: identifier, owner: nil) as? BrowserConsoleRowView)
            ?? {
                let created = BrowserConsoleRowView(frame: NSRect(x: 0, y: 0, width: tableColumn?.width ?? 440, height: 44))
                created.identifier = identifier
                return created
            }()
        cell.configure(with: entry, timeFormatter: Self.timeFormatter)
        return cell
    }

    func popoverWillShow(_ notification: Notification) {
        refreshLocalization()
        reloadData()
    }

    func popoverDidClose(_ notification: Notification) {
        reloadScheduled = false
    }

    private func bindObservations() {
        observations.removeAll()
        if let browser {
            browser.consoleLog.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.scheduleReload()
            }.store(in: &observations)
        }
        AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            if !AppSettings.shared.isCommandEnabled(.browserConsole) {
                self.dismiss()
            }
            self.updateStatusAndButtons()
        }.store(in: &observations)
        NotificationCenter.default.publisher(for: AppLocalization.didChange).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refreshLocalization()
        }.store(in: &observations)
    }

    private func performTableReload() {
        tableReloadCount += 1
        tableView.reloadData()
    }

    private func pruneRowHeightCache() {
        guard let browser else {
            cachedRowHeights.removeAll()
            return
        }
        let liveIDs = Set(browser.consoleLog.entries.map(\.id))
        cachedRowHeights = cachedRowHeights.filter { liveIDs.contains($0.key) }
    }

    private func scheduleReload() {
        guard popover.isShown, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            guard self.popover.isShown else { return }
            self.reloadData()
        }
    }

    private func updateStatusAndButtons() {
        let totalCount = browser?.consoleLog.entries.count ?? 0
        let dropped = browser?.consoleLog.droppedCount ?? 0
        let hasFiltered = !filteredEntries.isEmpty

        if hasFiltered {
            emptyStateView.isHidden = true
            scrollView.isHidden = false
        } else {
            scrollView.isHidden = true
            emptyStateView.isHidden = false
            emptyStateLabel.stringValue =
                totalCount == 0
                ? String(localized: "No console messages")
                : String(localized: "No matching console messages")
        }

        if dropped > 0 {
            droppedLabel.stringValue = String(localized: "Dropped: \(dropped)")
            droppedLabel.isHidden = false
        } else {
            droppedLabel.stringValue = ""
            droppedLabel.isHidden = true
        }

        clearButton.isEnabled = totalCount > 0
        copyButton.isEnabled = hasFiltered
        let canDraft =
            hasFiltered
            && AppSettings.shared.isCommandEnabled(.agentContextDraft)
            && (browser.flatMap { resolvedDraftOwner(for: $0) } != nil)
        addToDraftButton.isEnabled = canDraft
    }

    private func resolvedDraftOwner(for browser: BrowserTab) -> (project: Project, manager: TerminalManager)? {
        if let container = browser.webView.hostContainer,
            let owner = container.draftOwner
        {
            return owner
        }
        guard let manager, !browser.isClosed, browser.belongs(to: manager),
            let projectID = browser.projectID,
            let project = manager.projects.first(where: { $0.id == projectID }),
            project.tabs.contains(where: { tab in
                tab.allContents.contains {
                    if case .browser(let item) = $0 { return item === browser }
                    return false
                }
            })
        else { return nil }
        return (project, manager)
    }

    @objc private func filterChanged(_ sender: NSSegmentedControl) {
        onFocusRequested?()
        if let filter = BrowserConsoleLog.Filter(rawValue: sender.selectedSegment) {
            setFilter(filter)
        }
    }

    @objc private func clearAction(_ sender: NSButton) {
        onFocusRequested?()
        clearLog()
    }

    @objc private func copyAction(_ sender: NSButton) {
        onFocusRequested?()
        copyFiltered()
    }

    @objc private func addToDraftAction(_ sender: NSButton) {
        onFocusRequested?()
        addFilteredToAgentDraft()
    }
}

@MainActor
private final class BrowserConsoleRowView: NSTableCellView {
    private let iconView = NSImageView()
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let locationLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let divider = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        iconView.imageScaling = .scaleProportionallyDown
        iconView.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 3
        badgeLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)
        badgeContainer.setContentHuggingPriority(.required, for: .horizontal)

        locationLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        locationLabel.textColor = .secondaryLabelColor
        locationLabel.lineBreakMode = .byTruncatingMiddle
        locationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        timeLabel.textColor = .tertiaryLabelColor
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        messageLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        messageLabel.textColor = .labelColor
        messageLabel.isSelectable = true
        messageLabel.allowsEditingTextAttributes = false
        messageLabel.maximumNumberOfLines = 0
        messageLabel.cell?.wraps = true
        messageLabel.lineBreakMode = .byWordWrapping

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        let header = NSStackView(views: [iconView, badgeContainer, NSView(), locationLabel, timeLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        for subview in [header, messageLabel, divider] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }

        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 1),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -1),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 4),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -4),

            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            header.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            messageLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 3),
            messageLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            messageLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),

            divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        super.updateLayer()
        divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
    }

    func configure(with entry: BrowserConsoleEntry, timeFormatter: DateFormatter) {
        let tint = entry.level.tintColor
        iconView.image = NSImage(systemSymbolName: entry.level.symbolName, accessibilityDescription: entry.level.label)
        iconView.contentTintColor = tint
        badgeLabel.stringValue = entry.level.label.uppercased()
        badgeLabel.textColor = tint
        badgeContainer.layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
        locationLabel.stringValue = entry.locationText ?? ""
        locationLabel.toolTip = entry.locationText
        locationLabel.isHidden = entry.locationText == nil
        timeLabel.stringValue = timeFormatter.string(from: entry.timestamp)
        messageLabel.stringValue = entry.message
    }
}

/// Pure AppKit right-side browser toolbar controls: zoom pill, viewport pill, console badge button, Share, and Open External.
@MainActor
final class BrowserToolbarControlsNSView: NSView {
    let zoomButton = NSButton(title: "", target: nil, action: nil)
    let viewportButton = NSButton(title: "", target: nil, action: nil)
    let consoleButton = NSButton(title: "", target: nil, action: nil)
    let shareButton = NSButton(title: "", target: nil, action: nil)
    let openExternalButton = NSButton(title: "", target: nil, action: nil)

    private let stack = NSStackView()
    private weak var browser: BrowserTab?
    private weak var manager: TerminalManager?
    private var onFocused: () -> Void = {}
    private var observations: [AnyCancellable] = []
    private var lastToggleConsoleRequest: UInt = 0
    private var lastToggleViewportRequest: UInt = 0
    private(set) var consolePopover: BrowserConsolePopoverController?
    private(set) var viewportPopover: BrowserViewportPopoverController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        zoomButton.isBordered = false
        zoomButton.wantsLayer = true
        zoomButton.layer?.cornerRadius = 5
        zoomButton.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        zoomButton.contentTintColor = .labelColor
        zoomButton.target = self
        zoomButton.action = #selector(resetZoomClicked)
        zoomButton.setContentHuggingPriority(.required, for: .horizontal)
        zoomButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        viewportButton.isBordered = false
        viewportButton.wantsLayer = true
        viewportButton.layer?.cornerRadius = 5
        viewportButton.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        viewportButton.contentTintColor = .labelColor
        viewportButton.target = self
        viewportButton.action = #selector(viewportClicked)
        viewportButton.setContentHuggingPriority(.required, for: .horizontal)
        viewportButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        consoleButton.isBordered = false
        consoleButton.wantsLayer = true
        consoleButton.layer?.cornerRadius = 5
        consoleButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        consoleButton.target = self
        consoleButton.action = #selector(consoleClicked)
        consoleButton.setContentHuggingPriority(.required, for: .horizontal)
        consoleButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        for (button, symbol, action) in [
            (shareButton, "square.and.arrow.up", #selector(shareClicked)),
            (openExternalButton, "arrow.up.right.square", #selector(openExternalClicked)),
        ] {
            button.cell = CenteredIconButtonCell(textCell: "")
            button.isBordered = false
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.contentTintColor = .labelColor
            button.target = self
            button.action = action
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28),
                button.heightAnchor.constraint(equalToConstant: 28),
            ])
        }

        zoomButton.translatesAutoresizingMaskIntoConstraints = false
        viewportButton.translatesAutoresizingMaskIntoConstraints = false
        consoleButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            zoomButton.heightAnchor.constraint(equalToConstant: 22),
            viewportButton.heightAnchor.constraint(equalToConstant: 26),
            viewportButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            consoleButton.heightAnchor.constraint(equalToConstant: 26),
            consoleButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        for control in [zoomButton, viewportButton, consoleButton, shareButton, openExternalButton] {
            stack.addArrangedSubview(control)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        stack.fittingSize
    }

    func update(
        browser: BrowserTab,
        manager: TerminalManager,
        onFocused: @escaping () -> Void
    ) {
        self.manager = manager
        self.onFocused = onFocused
        consolePopover?.manager = manager
        consolePopover?.onFocusRequested = onFocused
        viewportPopover?.onFocusRequested = onFocused
        if self.browser !== browser {
            consolePopover?.dismiss()
            viewportPopover?.dismiss()
            self.browser = browser
            lastToggleConsoleRequest = browser.toggleConsoleRequest
            lastToggleViewportRequest = browser.toggleViewportRequest
            consolePopover = BrowserConsolePopoverController(browser: browser, manager: manager)
            consolePopover?.onFocusRequested = onFocused
            viewportPopover = BrowserViewportPopoverController(browser: browser)
            viewportPopover?.onFocusRequested = onFocused
            bindObservations(to: browser)
        }
        refresh()
    }

    func tearDown() {
        consolePopover?.dismiss()
        consolePopover = nil
        viewportPopover?.dismiss()
        viewportPopover = nil
        observations.removeAll()
        browser = nil
    }

    private func bindObservations(to browser: BrowserTab) {
        observations.removeAll()
        browser.$pageZoom.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        browser.$viewportState.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        browser.$urlString.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        browser.$isLoading.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        browser.consoleLog.$errorCount.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        browser.$toggleConsoleRequest.receive(on: DispatchQueue.main).sink { [weak self] request in
            guard let self, request != self.lastToggleConsoleRequest else { return }
            self.lastToggleConsoleRequest = request
            self.toggleConsolePopover()
        }.store(in: &observations)
        browser.$toggleViewportRequest.receive(on: DispatchQueue.main).sink { [weak self] request in
            guard let self, request != self.lastToggleViewportRequest else { return }
            self.lastToggleViewportRequest = request
            self.toggleViewportPopover()
        }.store(in: &observations)
        AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        NotificationCenter.default.publisher(for: AppLocalization.didChange).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
    }

    func refresh() {
        guard let browser else { return }
        let settings = AppSettings.shared

        if browser.isZoomed {
            let percent = Int((browser.pageZoom * 100).rounded())
            zoomButton.title = " \(percent)% "
            zoomButton.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            let resetLabel = String(localized: "Reset zoom to 100%")
            zoomButton.toolTip = resetLabel
            zoomButton.setAccessibilityLabel(resetLabel)
            zoomButton.setAccessibilityValue("\(percent)%")
            zoomButton.isEnabled = settings.isCommandEnabled(.browserResetZoom)
            zoomButton.isHidden = false
        } else {
            zoomButton.isHidden = true
        }

        let viewportState = browser.viewportState
        viewportButton.isEnabled = settings.isCommandEnabled(.browserViewport)
        if let dimension = viewportState.dimensionLabel {
            viewportButton.image = NSImage(systemSymbolName: viewportState.preset.symbolName, accessibilityDescription: nil)
            viewportButton.imagePosition = .imageLeading
            viewportButton.title = "\(dimension) "
            viewportButton.contentTintColor = Theme.accent
            viewportButton.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.14).cgColor
            let label = String(localized: "Responsive Viewport (\(dimension))")
            viewportButton.toolTip = label
            viewportButton.setAccessibilityLabel(label)
            viewportButton.setAccessibilityValue(dimension)
        } else {
            viewportButton.image = NSImage(systemSymbolName: viewportState.preset.symbolName, accessibilityDescription: nil)
            viewportButton.imagePosition = .imageOnly
            viewportButton.title = ""
            viewportButton.contentTintColor = .labelColor
            viewportButton.layer?.backgroundColor = NSColor.clear.cgColor
            let label = AppCommand.browserViewport.title
            viewportButton.toolTip = label
            viewportButton.setAccessibilityLabel(label)
            viewportButton.setAccessibilityValue(BrowserViewportPreset.responsive.title)
        }

        let errors = browser.consoleLog.errorCount
        let consoleEnabled = settings.isCommandEnabled(.browserConsole)
        consoleButton.isEnabled = consoleEnabled
        if errors > 0 {
            consoleButton.image = NSImage(systemSymbolName: "exclamationmark.octagon.fill", accessibilityDescription: nil)
            consoleButton.imagePosition = .imageLeading
            consoleButton.title = "\(errors) "
            consoleButton.contentTintColor = .systemRed
            consoleButton.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.12).cgColor
            let label = String(localized: "Browser Console (Errors: \(errors))")
            consoleButton.toolTip = label
            consoleButton.setAccessibilityLabel(label)
        } else {
            consoleButton.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
            consoleButton.imagePosition = .imageOnly
            consoleButton.title = ""
            consoleButton.contentTintColor = .labelColor
            consoleButton.layer?.backgroundColor = NSColor.clear.cgColor
            let label = AppCommand.browserConsole.title
            consoleButton.toolTip = label
            consoleButton.setAccessibilityLabel(label)
        }

        let shareURL = browser.shareURL
        let shareLabel = String(localized: "Share")
        shareButton.isEnabled = shareURL != nil
        shareButton.toolTip = shareLabel
        shareButton.setAccessibilityLabel(shareLabel)

        let openExternalLabel = String(localized: "Open in Default Browser")
        openExternalButton.isEnabled = shareURL != nil && settings.isCommandEnabled(.openInDefaultBrowser)
        openExternalButton.toolTip = openExternalLabel
        openExternalButton.setAccessibilityLabel(openExternalLabel)

        invalidateIntrinsicContentSize()
    }

    func toggleViewportPopover() {
        guard AppSettings.shared.isCommandEnabled(.browserViewport), window != nil else { return }
        viewportPopover?.toggle(relativeTo: viewportButton.bounds, of: viewportButton, preferredEdge: .minY)
    }

    func toggleConsolePopover() {
        guard AppSettings.shared.isCommandEnabled(.browserConsole), window != nil else { return }
        consolePopover?.toggle(relativeTo: consoleButton.bounds, of: consoleButton, preferredEdge: .minY)
    }

    @objc private func resetZoomClicked() {
        onFocused()
        browser?.resetZoom()
    }

    @objc private func viewportClicked() {
        onFocused()
        toggleViewportPopover()
    }

    @objc private func consoleClicked() {
        onFocused()
        toggleConsolePopover()
    }

    @objc private func shareClicked() {
        onFocused()
        guard let url = browser?.shareURL else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: shareButton.bounds, of: shareButton, preferredEdge: .minY)
    }

    @objc private func openExternalClicked() {
        onFocused()
        browser?.openInDefaultBrowser()
    }
}

/// Menu target keeping weak references so a dismissed context menu never retains a closed browser.
@MainActor
final class BrowserConsoleErrorsDraftMenuTarget: NSObject, NSMenuItemValidation {
    private weak var webView: BrowserWebView?
    private weak var browser: BrowserTab?
    private weak var project: Project?
    private weak var manager: TerminalManager?

    init(webView: BrowserWebView, browser: BrowserTab, project: Project, manager: TerminalManager) {
        self.webView = webView
        self.browser = browser
        self.project = project
        self.manager = manager
    }

    private func isValid() -> Bool {
        guard AppSettings.shared.isCommandEnabled(.browserConsole),
            AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let webView, let browser, !browser.isClosed,
            browser.consoleLog.errorCount > 0,
            let project, let manager,
            let owner = webView.hostContainer?.draftOwner,
            owner.project === project, owner.manager === manager
        else { return false }
        return true
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        isValid()
    }

    @objc func addConsoleErrors(_ sender: NSMenuItem) {
        guard isValid(), let browser, let project, let manager else { return }
        let markdown = browser.consoleLog.formattedMarkdown(
            filter: .errors,
            pageURL: browser.webView.url,
            pageTitle: browser.title,
            displayURL: { browser.displayed($0) }
        )
        guard !markdown.isEmpty else { return }
        let source = browser.consoleLog.draftSource(
            filter: .errors,
            pageTitle: browser.title,
            pageURL: browser.webView.url,
            displayURL: { browser.displayed($0) }
        )
        AgentContextDraftController.shared.append(markdown, source: source, for: project, manager: manager)
    }
}

extension PaletteCommand {
    @MainActor
    static func browserZoomAndConsoleCommands(for manager: TerminalManager) -> [PaletteCommand] {
        guard manager.hasSelectedBrowser else { return [] }
        let settings = AppSettings.shared
        var commands: [PaletteCommand] = []
        if manager.canZoomInSelectedBrowser {
            commands.append(
                PaletteCommand(
                    id: AppCommand.browserZoomIn.rawValue,
                    verbatimTitle: AppCommand.browserZoomIn.title,
                    systemImage: "plus.magnifyingglass",
                    shortcut: settings.resolvedCommandShortcut(for: .browserZoomIn)?.displayString
                ) {
                    manager.zoomInSelectedBrowser()
                }
            )
        }
        if manager.canZoomOutSelectedBrowser {
            commands.append(
                PaletteCommand(
                    id: AppCommand.browserZoomOut.rawValue,
                    verbatimTitle: AppCommand.browserZoomOut.title,
                    systemImage: "minus.magnifyingglass",
                    shortcut: settings.resolvedCommandShortcut(for: .browserZoomOut)?.displayString
                ) {
                    manager.zoomOutSelectedBrowser()
                }
            )
        }
        if manager.canResetZoomInSelectedBrowser {
            commands.append(
                PaletteCommand(
                    id: AppCommand.browserResetZoom.rawValue,
                    verbatimTitle: AppCommand.browserResetZoom.title,
                    systemImage: "1.magnifyingglass",
                    shortcut: settings.resolvedCommandShortcut(for: .browserResetZoom)?.displayString
                ) {
                    manager.resetZoomInSelectedBrowser()
                }
            )
        }
        if settings.isCommandEnabled(.browserViewport) {
            commands.append(
                PaletteCommand(
                    id: AppCommand.browserViewport.rawValue,
                    verbatimTitle: AppCommand.browserViewport.title,
                    systemImage: "aspectratio",
                    shortcut: settings.resolvedCommandShortcut(for: .browserViewport)?.displayString
                ) {
                    manager.toggleSelectedBrowserViewport()
                }
            )
        }
        if settings.isCommandEnabled(.browserConsole) {
            commands.append(
                PaletteCommand(
                    id: AppCommand.browserConsole.rawValue,
                    verbatimTitle: AppCommand.browserConsole.title,
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    shortcut: settings.resolvedCommandShortcut(for: .browserConsole)?.displayString
                ) {
                    manager.toggleSelectedBrowserConsole()
                }
            )
        }
        return commands
    }
}
