//
//  BrowserElementPicker.swift
//  zshell
//

import AppKit
import Combine
import WebKit

/// Structured context captured from a single picked DOM element, bounded and
/// sanitized before formatting into an `AgentContextDraft`.
struct BrowserPickedElement: Equatable {
    struct StyleProperty: Equatable {
        let name: String
        let value: String
    }

    static let maximumTextCharacters = 500
    static let maximumHTMLCharacters = 1_200
    static let maximumFormattedBytes = 8_192

    private static let allowedStyleProperties: [String] = [
        "display",
        "position",
        "font-family",
        "font-size",
        "font-weight",
        "color",
        "background-color",
        "padding",
        "margin",
        "border",
        "border-radius",
        "gap",
        "flex-direction",
        "grid-template-columns",
    ]

    let pageTitle: String?
    let pageURL: String?
    let selector: String
    let tag: String
    let id: String?
    let classes: [String]
    let role: String?
    let ariaLabel: String?
    let name: String?
    let type: String?
    let href: String?
    let rect: CGRect
    let styles: [StyleProperty]
    let textExcerpt: String?
    let htmlSnippet: String?

    init?(
        messageBody: Any,
        pageTitle: String?,
        pageURL: URL?,
        displayURL: (URL) -> URL = { $0 }
    ) {
        guard let dict = messageBody as? [String: Any],
            let rawTag = dict["tag"] as? String,
            let tag = Self.inlineSanitized(rawTag, maxCharacters: 64)?.lowercased(),
            let rawSelector = dict["selector"] as? String,
            let selector = Self.inlineSanitized(rawSelector, maxCharacters: 500),
            let rectDict = dict["rect"] as? [String: Any],
            let x = Self.finiteNumber(rectDict["x"]),
            let y = Self.finiteNumber(rectDict["y"]),
            let width = Self.finiteNumber(rectDict["width"]),
            let height = Self.finiteNumber(rectDict["height"]),
            width >= 0, height >= 0
        else { return nil }

        let fallbackTitle = dict["pageTitle"] as? String
        let resolvedTitle = Self.inlineSanitized(pageTitle ?? fallbackTitle, maxCharacters: 320)
        let resolvedURL: String? = pageURL.flatMap { url in
            guard url.absoluteString != "about:blank", url.scheme != nil else { return nil }
            return Self.inlineSanitized(displayURL(url).absoluteString, maxCharacters: 500)
        }

        let rawClasses = dict["classes"] as? [Any] ?? []
        let classes = Array(
            rawClasses.compactMap { ($0 as? String).flatMap { Self.inlineSanitized($0, maxCharacters: 80) } }
                .prefix(16))

        let rawHref = Self.inlineSanitized(dict["href"] as? String, maxCharacters: 500)
        let normalizedHref = rawHref.map { value -> String in
            if let parsed = URL(string: value), let scheme = parsed.scheme?.lowercased(),
                scheme == "http" || scheme == "https"
            {
                return Self.inlineSanitized(displayURL(parsed).absoluteString, maxCharacters: 500) ?? value
            }
            return value
        }

        let rawStyles = dict["styles"] as? [String: Any] ?? [:]
        let displayValue = Self.inlineSanitized(rawStyles["display"] as? String, maxCharacters: 64) ?? ""
        var styles: [StyleProperty] = []
        for property in Self.allowedStyleProperties {
            guard let rawValue = rawStyles[property] as? String,
                let value = Self.inlineSanitized(rawValue, maxCharacters: 160),
                !Self.isNoiseStyle(property: property, value: value, display: displayValue)
            else { continue }
            styles.append(StyleProperty(name: property, value: value))
        }

        self.pageTitle = resolvedTitle
        self.pageURL = resolvedURL
        self.selector = selector
        self.tag = tag
        self.id = Self.inlineSanitized(dict["id"] as? String, maxCharacters: 160)
        self.classes = classes
        self.role = Self.inlineSanitized(dict["role"] as? String, maxCharacters: 80)
        self.ariaLabel = Self.inlineSanitized(dict["ariaLabel"] as? String, maxCharacters: 240)
        self.name = Self.inlineSanitized(dict["name"] as? String, maxCharacters: 160)
        self.type = Self.inlineSanitized(dict["type"] as? String, maxCharacters: 80)
        self.href = normalizedHref
        self.rect = CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
        self.styles = styles
        self.textExcerpt = Self.multilineSanitized(dict["text"] as? String, maxCharacters: Self.maximumTextCharacters)
        self.htmlSnippet = Self.multilineSanitized(dict["html"] as? String, maxCharacters: Self.maximumHTMLCharacters)
    }

    var draftSource: AgentContextDraft.Source {
        let detail = pageURL ?? pageTitle
        return AgentContextDraft.Source(kind: .browserElement, title: selector, command: detail)
    }

    func formattedMarkdown() -> String {
        var lines: [String] = ["### Browser Element"]
        if let pageLine = Self.pageDescription(title: pageTitle, url: pageURL) {
            lines.append("- Page: \(pageLine)")
        }
        lines.append("- Selector: \(Self.inlineCode(selector))")

        var attributes: [String] = []
        if let id { attributes.append("id: \(Self.inlineCode(id))") }
        if !classes.isEmpty { attributes.append("classes: \(Self.inlineCode(classes.joined(separator: " ")))") }
        if let role { attributes.append("role: \(Self.inlineCode(role))") }
        if let ariaLabel { attributes.append("aria-label: \(Self.inlineCode(ariaLabel))") }
        if let name { attributes.append("name: \(Self.inlineCode(name))") }
        if let type { attributes.append("type: \(Self.inlineCode(type))") }
        if let href { attributes.append("href: \(Self.inlineCode(href))") }
        let elementSummary =
            attributes.isEmpty
            ? Self.inlineCode("<\(tag)>")
            : "\(Self.inlineCode("<\(tag)>")) (\(attributes.joined(separator: ", ")))"
        lines.append("- Element: \(elementSummary)")

        lines.append(
            "- Bounding Box: x=\(Int(rect.origin.x)), y=\(Int(rect.origin.y)), width=\(Int(rect.size.width)), height=\(Int(rect.size.height))"
        )

        if !styles.isEmpty {
            let formattedStyles = styles.map { "\($0.name): \($0.value)" }.joined(separator: "; ")
            lines.append("- Computed Styles: \(Self.inlineCode(formattedStyles))")
        }

        if let textExcerpt {
            let indented = textExcerpt.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "  \($0)" }
                .joined(separator: "\n")
            lines.append("- Text:\n\(indented)")
        }

        if let htmlSnippet {
            let fence = Self.codeFence(avoiding: htmlSnippet)
            lines.append("- HTML:\n\(fence)html\n\(htmlSnippet)\n\(fence)")
        }

        let joined = lines.joined(separator: "\n")
        return Self.truncatedUTF8(joined, maxBytes: Self.maximumFormattedBytes)
    }

    static func pageDescription(title: String?, url: String?) -> String? {
        switch (title, url) {
        case (let title?, let url?) where title != url:
            return "\(title) — \(url)"
        case (let title?, _):
            return title
        case (_, let url?):
            return url
        case (nil, nil):
            return nil
        }
    }

    static func inlineSanitized(_ value: String?, maxCharacters: Int) -> String? {
        guard let value else { return nil }
        var scalars = String.UnicodeScalarView()
        var previousWasSpace = true
        for scalar in value.unicodeScalars {
            if scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}" {
                if !previousWasSpace {
                    scalars.append(" ")
                    previousWasSpace = true
                }
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    scalars.append(" ")
                    previousWasSpace = true
                }
                continue
            }
            scalars.append(scalar)
            previousWasSpace = false
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return truncatedCharacters(cleaned, maxCharacters: maxCharacters)
    }

    static func multilineSanitized(_ value: String?, maxCharacters: Int) -> String? {
        guard let value else { return nil }
        let normalized =
            value
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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
        let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return truncatedCharacters(trimmed, maxCharacters: maxCharacters)
    }

    private static func truncatedCharacters(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        guard maxCharacters > 3 else { return String(text.prefix(maxCharacters)) }
        return String(text.prefix(maxCharacters - 3)) + "..."
    }

    private static func truncatedUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var result = ""
        var bytes = 0
        let suffix = "..."
        let limit = max(0, maxBytes - suffix.utf8.count)
        for character in text {
            let count = character.utf8.count
            if bytes + count > limit { break }
            result.append(character)
            bytes += count
        }
        return result + suffix
    }

    private static func inlineCode(_ value: String) -> String {
        let longestRun = longestBacktickRun(in: value)
        let ticks = String(repeating: "`", count: longestRun + 1)
        if value.hasPrefix("`") || value.hasSuffix("`") || value.hasPrefix(" ") || value.hasSuffix(" ") {
            return "\(ticks) \(value) \(ticks)"
        }
        return "\(ticks)\(value)\(ticks)"
    }

    private static func codeFence(avoiding content: String) -> String {
        let count = max(3, longestBacktickRun(in: content) + 1)
        return String(repeating: "`", count: count)
    }

    private static func longestBacktickRun(in value: String) -> Int {
        var longest = 0
        var current = 0
        for character in value {
            if character == "`" {
                current += 1
                longest = max(longest, current)
            } else {
                current = 0
            }
        }
        return longest
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func isNoiseStyle(property: String, value: String, display: String) -> Bool {
        let lowered = value.lowercased()
        switch property {
        case "position":
            return lowered == "static"
        case "font-weight":
            return lowered == "400" || lowered == "normal"
        case "background-color":
            return lowered == "rgba(0, 0, 0, 0)" || lowered == "transparent"
        case "padding", "margin", "border-radius":
            return lowered == "0px"
        case "border":
            return lowered == "none" || lowered.hasPrefix("0px none") || lowered.hasPrefix("0px ")
        case "gap":
            return lowered == "normal" || lowered == "0px" || lowered == "0px 0px"
        case "flex-direction":
            return !display.lowercased().contains("flex")
        case "grid-template-columns":
            return !display.lowercased().contains("grid") || lowered == "none"
        default:
            return false
        }
    }
}

/// Formats browser page text selections into bounded Markdown entries for
/// `AgentContextDraft`, preserving full text or returning `nil` if oversized.
enum BrowserSelectionDraftFormatter {
    static func format(
        selection: String?,
        pageTitle: String?,
        pageURL: URL?,
        displayURL: (URL) -> URL = { $0 }
    ) -> (text: String?, source: AgentContextDraft.Source) {
        let cleanTitle = BrowserPickedElement.inlineSanitized(pageTitle, maxCharacters: 320)
        let cleanURL: String? = pageURL.flatMap { url in
            guard url.absoluteString != "about:blank", url.scheme != nil else { return nil }
            return BrowserPickedElement.inlineSanitized(displayURL(url).absoluteString, maxCharacters: 500)
        }
        let sourceTitle = cleanTitle ?? cleanURL ?? ""
        let sourceCommand = (cleanURL != nil && cleanURL != sourceTitle) ? cleanURL : nil
        let source = AgentContextDraft.Source(kind: .browserSelection, title: sourceTitle, command: sourceCommand)

        guard let selection, !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, source)
        }
        var headerLines = ["### Browser Selection"]
        if let pageLine = BrowserPickedElement.pageDescription(title: cleanTitle, url: cleanURL) {
            headerLines.append("- Page: \(pageLine)")
        }
        let header = headerLines.joined(separator: "\n") + "\n\n"
        guard header.utf8.count + selection.utf8.count <= AgentContextDraft.maximumBytes else {
            return (nil, source)
        }
        return (header + selection, source)
    }
}

/// Weak wrapper so `WKUserContentController` never retains `BrowserElementPicker`
/// across tab closure or replacement.
private final class BrowserElementPickerMessageBridge: NSObject, WKScriptMessageHandler {
    weak var picker: BrowserElementPicker?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        picker?.handleScriptMessage(message)
    }
}

/// Interactive pure-AppKit element picker attached to `BrowserWebViewContainer`.
/// Mirrors `BrowserFind`: injects an isolated overlay script in
/// `WKContentWorld.defaultClient`, intercepts clicks without firing page
/// handlers, and appends bounded element context to the owning project's draft.
@MainActor
final class BrowserElementPicker: NSObject {
    static let messageName = "zshellElementPicker"

    let bar = BrowserElementPickerBar()
    private weak var webView: BrowserWebView?
    private weak var host: BrowserWebViewContainer?
    private weak var activeProject: Project?
    private weak var activeManager: TerminalManager?
    private var activeDocumentRevision: UInt = 0
    private var activeSessionToken: String?
    private let messageBridge = BrowserElementPickerMessageBridge()
    private var isMessageHandlerInstalled = false
    private var observations: [AnyCancellable] = []

    private(set) var isActive = false

    var canActivate: Bool {
        guard AppSettings.shared.isCommandEnabled(.browserPickElementForAgentDraft),
            AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let host, host.isPickerTarget
        else { return false }
        return true
    }

    init(webView: BrowserWebView) {
        self.webView = webView
        super.init()
        bar.controller = self
        messageBridge.picker = self
        observations = [
            AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refreshSettings()
            },
            NotificationCenter.default.publisher(for: AppLocalization.didChange).sink { [weak self] _ in
                self?.bar.refreshLocalization()
            },
            Theme.changes.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.bar.refreshAppearance()
            },
        ]
        bar.refreshLocalization()
        bar.refreshAppearance()
    }

    func attach(to host: BrowserWebViewContainer) {
        if self.host !== host { deactivate(restoringFocus: false) }
        self.host = host
    }

    func detach(from host: BrowserWebViewContainer) {
        guard self.host === host else { return }
        deactivate(restoringFocus: false)
        self.host = nil
    }

    func focusPane() {
        guard let webView,
            host?.window != nil, host?.isHiddenOrHasHiddenAncestor == false
        else { return }
        webView.onFocused?()
    }

    func toggle() {
        if isActive {
            deactivate(restoringFocus: true)
        } else {
            activate()
        }
    }

    func activate() {
        guard canActivate, let webView, let host, let browser = webView.browserTab,
            let owner = host.draftOwner
        else { return }
        if isActive { return }

        installMessageHandlerIfNeeded(on: webView)
        let token = UUID().uuidString
        activeSessionToken = token
        activeProject = owner.project
        activeManager = owner.manager
        activeDocumentRevision = browser.automation.documentRevision
        isActive = true

        bar.refreshLocalization()
        bar.refreshAppearance()
        host.showElementPickerBar(bar, visible: true)
        host.layoutSubtreeIfNeeded()
        if let window = webView.window {
            window.makeFirstResponder(webView)
        }

        let accentHex = Self.accentHexColor(for: host.effectiveAppearance)
        webView.callAsyncJavaScript(
            Self.activationScript,
            arguments: ["token": token, "accentColor": accentHex],
            in: nil,
            in: .defaultClient
        ) { [weak self] result in
            guard let self, self.activeSessionToken == token else { return }
            if case .failure = result {
                self.deactivate(restoringFocus: false)
            }
        }
    }

    func deactivate(restoringFocus: Bool = true) {
        let wasActive = isActive
        let shouldRestore = restoringFocus && wasActive && host?.isFindTarget == true
        activeSessionToken = nil
        activeProject = nil
        activeManager = nil
        isActive = false
        host?.showElementPickerBar(bar, visible: false)

        if let webView {
            if wasActive {
                webView.evaluateJavaScript(Self.teardownScript, in: nil, in: .defaultClient, completionHandler: nil)
            }
            removeMessageHandlerIfInstalled(from: webView)
            if shouldRestore, let window = webView.window {
                window.makeFirstResponder(webView)
            }
        }
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        if isActive, Self.isPlainEscape(event) {
            deactivate(restoringFocus: true)
            return true
        }
        guard host?.isPickerTarget == true else { return false }
        if AppSettings.shared.matches(event, command: .browserPickElementForAgentDraft) {
            toggle()
            return true
        }
        return false
    }

    func handleEscape() -> Bool {
        guard isActive else { return false }
        deactivate(restoringFocus: true)
        return true
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard isActive,
            let expectedToken = activeSessionToken,
            let body = message.body as? [String: Any],
            let token = body["token"] as? String,
            token == expectedToken,
            let type = body["type"] as? String
        else { return }

        switch type {
        case "cancel":
            deactivate(restoringFocus: true)
        case "picked":
            let capturedProject = activeProject
            let capturedManager = activeManager
            let capturedRevision = activeDocumentRevision
            let currentWebView = webView
            let currentHost = host

            // Always tear down picker state cleanly even if ownership validation fails.
            deactivate(restoringFocus: false)

            guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
                AppSettings.shared.isCommandEnabled(.browserPickElementForAgentDraft),
                let webView = currentWebView,
                let host = currentHost,
                let browser = webView.browserTab,
                !browser.isClosed,
                browser.webView === webView,
                browser.automation.documentRevision == capturedRevision,
                let owner = host.draftOwner,
                let capturedProject,
                let capturedManager,
                owner.project === capturedProject,
                owner.manager === capturedManager,
                let payload = body["payload"],
                let element = BrowserPickedElement(
                    messageBody: payload,
                    pageTitle: webView.title,
                    pageURL: webView.url,
                    displayURL: { browser.displayed($0) }
                )
            else { return }

            AgentContextDraftController.shared.append(
                element.formattedMarkdown(),
                source: element.draftSource,
                for: owner.project,
                manager: owner.manager
            )
        default:
            break
        }
    }

    private func refreshSettings() {
        if isActive,
            !AppSettings.shared.isCommandEnabled(.browserPickElementForAgentDraft)
                || !AppSettings.shared.isCommandEnabled(.agentContextDraft)
        {
            deactivate(restoringFocus: true)
        }
    }

    private func installMessageHandlerIfNeeded(on webView: BrowserWebView) {
        guard !isMessageHandlerInstalled else { return }
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.messageName, contentWorld: .defaultClient)
        controller.add(messageBridge, contentWorld: .defaultClient, name: Self.messageName)
        isMessageHandlerInstalled = true
    }

    private func removeMessageHandlerIfInstalled(from webView: BrowserWebView) {
        guard isMessageHandlerInstalled else { return }
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Self.messageName,
            contentWorld: .defaultClient
        )
        isMessageHandlerInstalled = false
    }

    private static func isPlainEscape(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        guard modifiers.isEmpty else { return false }
        return event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}"
    }

    private static func accentHexColor(for appearance: NSAppearance) -> String {
        var resolved = NSColor.controlAccentColor
        appearance.performAsCurrentDrawingAppearance {
            resolved = Theme.accent
        }
        guard let rgb = resolved.usingColorSpace(.sRGB) else { return "#2f81f7" }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        return String(format: "#%02x%02x%02x", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    private static let teardownScript = #"""
        (() => {
          if (globalThis.__zshellElementPicker) {
            globalThis.__zshellElementPicker.teardown();
          }
        })()
        """#

    private static let activationScript = #"""
        if (globalThis.__zshellElementPicker) {
          globalThis.__zshellElementPicker.teardown();
        }
        const rootParent = document.documentElement || document.body;
        if (!rootParent) return false;

        const accent = typeof accentColor === "string" && /^#[0-9a-f]{6}$/i.test(accentColor)
          ? accentColor
          : "#2f81f7";

        const hexToRGBA = (hex, alpha) => {
          const r = parseInt(hex.slice(1, 3), 16);
          const g = parseInt(hex.slice(3, 5), 16);
          const b = parseInt(hex.slice(5, 7), 16);
          return `rgba(${r}, ${g}, ${b}, ${alpha})`;
        };

        const host = document.createElement("div");
        host.setAttribute("data-zshell-element-picker", "1");
        host.style.cssText =
          "position:fixed;inset:0;z-index:2147483647;pointer-events:none;margin:0;padding:0;border:0;background:transparent;";

        const shadow = host.attachShadow({ mode: "closed" });
        const style = document.createElement("style");
        style.textContent = `
          .zshell-picker-box {
            position: fixed;
            box-sizing: border-box;
            border: 1.5px solid ${accent};
            background: ${hexToRGBA(accent, 0.14)};
            border-radius: 3px;
            pointer-events: none;
            display: none;
          }
          .zshell-picker-badge {
            position: fixed;
            box-sizing: border-box;
            font: 500 11px/1.3 -apple-system, BlinkMacSystemFont, ui-sans-serif, system-ui, sans-serif;
            padding: 2px 6px;
            border-radius: 4px;
            background: rgba(20, 22, 26, 0.92);
            color: #f5f7fa;
            border: 1px solid rgba(255, 255, 255, 0.14);
            box-shadow: 0 2px 8px rgba(0, 0, 0, 0.24);
            white-space: nowrap;
            max-width: 340px;
            overflow: hidden;
            text-overflow: ellipsis;
            pointer-events: none;
            display: none;
          }
        `;
        const box = document.createElement("div");
        box.className = "zshell-picker-box";
        const badge = document.createElement("div");
        badge.className = "zshell-picker-badge";
        shadow.appendChild(style);
        shadow.appendChild(box);
        shadow.appendChild(badge);
        rootParent.appendChild(host);

        let hovered = null;
        let active = true;

        const isOverlay = (node) => !node || node === host || host.contains(node);

        const cssEscape = (value) => {
          if (typeof CSS !== "undefined" && typeof CSS.escape === "function") {
            return CSS.escape(value);
          }
          return String(value).replace(/([^\w-])/g, "\\$1");
        };

        const escapeAttrValue = (value) =>
          String(value).replace(/\\/g, "\\\\").replace(/"/g, '\\"');

        const deepElementFromPoint = (x, y) => {
          if (!Number.isFinite(x) || !Number.isFinite(y)) return null;
          let root = document;
          let current = null;
          for (let depth = 0; depth < 8; depth += 1) {
            const hit = root.elementFromPoint(x, y);
            if (!hit || isOverlay(hit) || hit === current) break;
            current = hit;
            if (hit.shadowRoot && typeof hit.shadowRoot.elementFromPoint === "function") {
              root = hit.shadowRoot;
            } else {
              break;
            }
          }
          return current;
        };

        const resolveElement = (event) => {
          let candidate = null;
          if (
            typeof event.clientX === "number" &&
            typeof event.clientY === "number" &&
            (event.clientX !== 0 || event.clientY !== 0)
          ) {
            candidate = deepElementFromPoint(event.clientX, event.clientY);
          }
          if (!candidate || isOverlay(candidate)) {
            let target = event.target;
            if (target && target.nodeType === Node.TEXT_NODE) {
              target = target.parentElement;
            }
            if (target instanceof Element && !isOverlay(target)) {
              candidate = target;
            }
          }
          return candidate;
        };

        const badgeLabel = (el, rect) => {
          let label = el.tagName.toLowerCase();
          if (el.id) {
            label += "#" + el.id.slice(0, 32);
          } else if (el.classList && el.classList.length > 0) {
            const classes = Array.from(el.classList)
              .filter(Boolean)
              .slice(0, 2)
              .map((name) => "." + name.slice(0, 24))
              .join("");
            label += classes;
          }
          return `${label} · ${Math.round(rect.width)}×${Math.round(rect.height)}`;
        };

        const renderHighlight = (el) => {
          if (!active || !el || !el.isConnected || isOverlay(el)) {
            box.style.display = "none";
            badge.style.display = "none";
            return;
          }
          const rect = el.getBoundingClientRect();
          box.style.display = "block";
          box.style.left = `${rect.left}px`;
          box.style.top = `${rect.top}px`;
          box.style.width = `${Math.max(0, rect.width)}px`;
          box.style.height = `${Math.max(0, rect.height)}px`;

          badge.textContent = badgeLabel(el, rect);
          badge.style.display = "block";
          const badgeRect = badge.getBoundingClientRect();
          const viewportW = window.innerWidth || document.documentElement.clientWidth || 0;
          const viewportH = window.innerHeight || document.documentElement.clientHeight || 0;
          let top = rect.top - badgeRect.height - 6;
          if (top < 4) {
            top = rect.bottom + 6;
          }
          if (top + badgeRect.height > viewportH - 4) {
            top = Math.max(4, rect.top + 4);
          }
          const left = Math.max(4, Math.min(rect.left, Math.max(4, viewportW - badgeRect.width - 4)));
          badge.style.left = `${left}px`;
          badge.style.top = `${top}px`;
        };

        const isUniqueInRoot = (root, selector) => {
          try {
            return root.querySelectorAll(selector).length === 1;
          } catch (_) {
            return false;
          }
        };

        const buildLocalSelector = (el, root) => {
          const parts = [];
          let current = el;
          let depth = 0;
          while (current && current.nodeType === Node.ELEMENT_NODE && depth < 10) {
            const tag = current.tagName.toLowerCase();
            if (current.id) {
              const idSel = "#" + cssEscape(current.id);
              if (isUniqueInRoot(root, idSel)) {
                parts.unshift(idSel);
                break;
              }
            }
            let matchedTestAttr = null;
            for (const attr of ["data-testid", "data-test", "data-cy"]) {
              const attrVal = current.getAttribute(attr);
              if (attrVal && attrVal.length <= 80) {
                const attrSel = `${tag}[${attr}="${escapeAttrValue(attrVal)}"]`;
                if (isUniqueInRoot(root, attrSel)) {
                  matchedTestAttr = attrSel;
                  break;
                }
              }
            }
            if (matchedTestAttr) {
              parts.unshift(matchedTestAttr);
              break;
            }
            let segment = tag;
            if (current.classList && current.classList.length > 0) {
              const classes = Array.from(current.classList)
                .filter((name) => name && name.length <= 48)
                .slice(0, 2)
                .map((name) => "." + cssEscape(name))
                .join("");
              segment += classes;
            }
            const parent = current.parentElement;
            if (parent) {
              const siblings = Array.from(parent.children).filter(
                (child) => child.tagName === current.tagName
              );
              if (siblings.length > 1) {
                segment += `:nth-of-type(${siblings.indexOf(current) + 1})`;
              }
            }
            parts.unshift(segment);
            const candidate = parts.join(" > ");
            if (isUniqueInRoot(root, candidate)) {
              break;
            }
            if (tag === "body" || tag === "html") break;
            current = parent;
            depth += 1;
          }
          return parts.join(" > ") || el.tagName.toLowerCase();
        };

        const buildSelector = (el) => {
          const chain = [];
          let current = el;
          for (let depth = 0; depth < 6 && current; depth += 1) {
            const rootNode = current.getRootNode();
            if (rootNode instanceof ShadowRoot && rootNode.host) {
              chain.unshift(buildLocalSelector(current, rootNode));
              current = rootNode.host;
            } else {
              chain.unshift(buildLocalSelector(current, document));
              break;
            }
          }
          return chain.join(" >>> ");
        };

        const collectStyles = (el) => {
          const cs = window.getComputedStyle(el);
          const styles = {};
          const display = (cs.getPropertyValue("display") || "").trim();
          const set = (prop, value) => {
            const v = (value || "").trim();
            if (v) styles[prop] = v.slice(0, 160);
          };
          set("display", display);
          const position = (cs.getPropertyValue("position") || "").trim();
          if (position && position !== "static") set("position", position);
          set("font-family", cs.getPropertyValue("font-family"));
          set("font-size", cs.getPropertyValue("font-size"));
          const weight = (cs.getPropertyValue("font-weight") || "").trim();
          if (weight && weight !== "400" && weight !== "normal") set("font-weight", weight);
          set("color", cs.getPropertyValue("color"));
          const bg = (cs.getPropertyValue("background-color") || "").trim();
          if (bg && bg !== "rgba(0, 0, 0, 0)" && bg !== "transparent") set("background-color", bg);
          const padding = (cs.getPropertyValue("padding") || "").trim();
          if (padding && padding !== "0px") set("padding", padding);
          const margin = (cs.getPropertyValue("margin") || "").trim();
          if (margin && margin !== "0px") set("margin", margin);
          const borderWidth = (cs.getPropertyValue("border-top-width") || "").trim();
          const borderStyle = (cs.getPropertyValue("border-top-style") || "").trim();
          const border = (cs.getPropertyValue("border") || "").trim();
          if (border && !border.startsWith("0px none") && !border.startsWith("0px ")) {
            set("border", border);
          } else if (borderWidth && borderWidth !== "0px" && borderStyle && borderStyle !== "none") {
            const borderColor = (cs.getPropertyValue("border-top-color") || "").trim();
            set("border", `${borderWidth} ${borderStyle} ${borderColor}`.trim());
          }
          const radius = (cs.getPropertyValue("border-radius") || "").trim();
          if (radius && radius !== "0px") set("border-radius", radius);
          const gap = (cs.getPropertyValue("gap") || "").trim();
          if (gap && gap !== "normal" && gap !== "0px" && gap !== "0px 0px") set("gap", gap);
          if (display.includes("flex")) {
            set("flex-direction", cs.getPropertyValue("flex-direction"));
          }
          if (display.includes("grid")) {
            const cols = (cs.getPropertyValue("grid-template-columns") || "").trim();
            if (cols && cols !== "none") set("grid-template-columns", cols);
          }
          return styles;
        };

        const visibleText = (el, maxChars) => {
          const raw = typeof el.innerText === "string" ? el.innerText : (el.textContent || "");
          const cleaned = raw
            .replace(/\r\n?/g, "\n")
            .split("\n")
            .map((line) => line.replace(/[ \t]+/g, " ").trim())
            .filter(Boolean)
            .join("\n");
          if (cleaned.length <= maxChars) return cleaned;
          return cleaned.slice(0, maxChars - 3) + "...";
        };

        const VOID_TAGS = new Set([
          "area", "base", "br", "col", "embed", "hr", "img", "input",
          "link", "meta", "param", "source", "track", "wbr"
        ]);
        const SKIP_TAGS = new Set(["script", "style", "noscript", "template"]);

        const escapeHTML = (str) =>
          str.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
        const escapeAttr = (str) =>
          escapeHTML(str).replace(/"/g, "&quot;");

        const serializeHTML = (rootEl, maxChars) => {
          let out = "";
          let truncated = false;
          let nodeBudget = 200;

          const append = (chunk) => {
            if (truncated) return false;
            if (out.length + chunk.length > maxChars) {
              const remaining = Math.max(0, maxChars - 3 - out.length);
              out += chunk.slice(0, remaining) + "...";
              truncated = true;
              return false;
            }
            out += chunk;
            return true;
          };

          const walk = (node) => {
            if (truncated || nodeBudget <= 0 || !node || isOverlay(node)) return;
            nodeBudget -= 1;
            if (node.nodeType === Node.TEXT_NODE) {
              const collapsed = (node.nodeValue || "").replace(/\s+/g, " ");
              if (collapsed.trim()) {
                append(escapeHTML(collapsed));
              }
              return;
            }
            if (node.nodeType !== Node.ELEMENT_NODE) return;
            const tag = node.tagName.toLowerCase();
            if (SKIP_TAGS.has(tag)) return;
            const isPassword = tag === "input" && (node.getAttribute("type") || "").toLowerCase() === "password";
            let open = `<${tag}`;
            for (const attr of Array.from(node.attributes || [])) {
              const name = attr.name;
              if (isPassword && name.toLowerCase() === "value") continue;
              let val = attr.value || "";
              if (/^data:/i.test(val) && val.length > 64) {
                val = "[data-uri]";
              } else if (val.length > 160) {
                val = val.slice(0, 157) + "...";
              }
              open += ` ${name}="${escapeAttr(val)}"`;
            }
            open += ">";
            if (!append(open)) return;
            if (VOID_TAGS.has(tag)) return;
            for (const child of Array.from(node.childNodes || [])) {
              walk(child);
              if (truncated) return;
            }
            append(`</${tag}>`);
          };

          walk(rootEl);
          return out;
        };

        const extractPayload = (el) => {
          const rect = el.getBoundingClientRect();
          return {
            pageTitle: String(document.title || "").slice(0, 320),
            selector: buildSelector(el).slice(0, 500),
            tag: el.tagName.toLowerCase().slice(0, 64),
            id: String(el.id || "").slice(0, 160),
            classes: Array.from(el.classList || []).slice(0, 16).map((c) => String(c).slice(0, 80)),
            role: String(el.getAttribute("role") || "").slice(0, 80),
            ariaLabel: String(el.getAttribute("aria-label") || "").slice(0, 240),
            name: String(el.getAttribute("name") || "").slice(0, 160),
            type: String(el.getAttribute("type") || "").slice(0, 80),
            href: String(el.getAttribute("href") || "").slice(0, 500),
            rect: {
              x: Math.round(rect.x),
              y: Math.round(rect.y),
              width: Math.round(rect.width),
              height: Math.round(rect.height),
            },
            styles: collectStyles(el),
            text: visibleText(el, 500),
            html: serializeHTML(el, 1200),
          };
        };

        const postMessage = (payload) => {
          try {
            window.webkit?.messageHandlers?.zshellElementPicker?.postMessage(payload);
          } catch (_) {}
        };

        const onMove = (event) => {
          if (!active) return;
          const target = resolveElement(event);
          if (target) {
            hovered = target;
            renderHighlight(target);
          }
        };

        const onScrollOrResize = () => {
          if (active && hovered) {
            renderHighlight(hovered);
          }
        };

        const swallowPrimaryPointer = (event) => {
          if (!active) return;
          if (typeof event.button === "number" && event.button !== 0) return;
          event.preventDefault();
          event.stopPropagation();
          event.stopImmediatePropagation();
        };

        const onClick = (event) => {
          if (!active) return;
          if (typeof event.button === "number" && event.button !== 0) return;
          event.preventDefault();
          event.stopPropagation();
          event.stopImmediatePropagation();
          const target = resolveElement(event) || hovered;
          const payload = target ? extractPayload(target) : null;
          teardown();
          if (payload) {
            postMessage({ type: "picked", token, payload });
          } else {
            postMessage({ type: "cancel", token });
          }
        };

        const onKeyDown = (event) => {
          if (!active) return;
          if (event.key === "Escape") {
            event.preventDefault();
            event.stopPropagation();
            event.stopImmediatePropagation();
            teardown();
            postMessage({ type: "cancel", token });
          }
        };

        const teardown = () => {
          if (!active) return;
          active = false;
          hovered = null;
          window.removeEventListener("pointermove", onMove, true);
          window.removeEventListener("mousemove", onMove, true);
          window.removeEventListener("scroll", onScrollOrResize, true);
          window.removeEventListener("resize", onScrollOrResize, true);
          window.removeEventListener("pointerdown", swallowPrimaryPointer, true);
          window.removeEventListener("mousedown", swallowPrimaryPointer, true);
          window.removeEventListener("pointerup", swallowPrimaryPointer, true);
          window.removeEventListener("mouseup", swallowPrimaryPointer, true);
          window.removeEventListener("dblclick", swallowPrimaryPointer, true);
          window.removeEventListener("click", onClick, true);
          window.removeEventListener("keydown", onKeyDown, true);
          host.remove();
          if (globalThis.__zshellElementPicker?.token === token) {
            delete globalThis.__zshellElementPicker;
          }
        };

        window.addEventListener("pointermove", onMove, true);
        window.addEventListener("mousemove", onMove, true);
        window.addEventListener("scroll", onScrollOrResize, true);
        window.addEventListener("resize", onScrollOrResize, true);
        window.addEventListener("pointerdown", swallowPrimaryPointer, true);
        window.addEventListener("mousedown", swallowPrimaryPointer, true);
        window.addEventListener("pointerup", swallowPrimaryPointer, true);
        window.addEventListener("mouseup", swallowPrimaryPointer, true);
        window.addEventListener("dblclick", swallowPrimaryPointer, true);
        window.addEventListener("click", onClick, true);
        window.addEventListener("keydown", onKeyDown, true);

        globalThis.__zshellElementPicker = { token, teardown };
        return true;
        """#
}

/// Compact pure-AppKit banner displayed at the top of `BrowserWebViewContainer`
/// while interactive element picking is active.
@MainActor
final class BrowserElementPickerBar: NSView {
    static let height: CGFloat = 36

    weak var controller: BrowserElementPicker?
    let pill = NSView()
    let iconView = NSImageView()
    let label = NSTextField(labelWithString: "")
    let cancelButton = BrowserElementPickerButton()
    private let divider = NSView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        identifier = NSUserInterfaceItemIdentifier("zshell.browser.elementPickerBar")

        pill.wantsLayer = true
        pill.layer?.cornerRadius = 8
        pill.layer?.borderWidth = 1

        iconView.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1

        cancelButton.bezelStyle = .recessed
        cancelButton.controlSize = .small
        cancelButton.font = .systemFont(ofSize: 11, weight: .medium)
        cancelButton.setButtonType(.momentaryPushIn)
        cancelButton.target = self
        cancelButton.action = #selector(cancelPicking)
        cancelButton.identifier = NSUserInterfaceItemIdentifier("zshell.browser.elementPickerCancel")

        divider.wantsLayer = true

        pill.addSubview(iconView)
        pill.addSubview(label)
        pill.addSubview(cancelButton)
        addSubview(pill)
        addSubview(divider)
        setAccessibilityElement(false)
        refreshLocalization()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshLocalization() {
        cancelButton.controller = controller
        label.stringValue = String(localized: "Click an element to add to Agent Draft")
        let cancelTitle = String(localized: "Cancel")
        cancelButton.title = cancelTitle
        cancelButton.toolTip = cancelTitle
        cancelButton.setAccessibilityLabel(cancelTitle)
        needsLayout = true
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            pill.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.10).cgColor
            pill.layer?.borderColor = Theme.accent.withAlphaComponent(0.28).cgColor
            iconView.contentTintColor = Theme.accent
            divider.layer?.backgroundColor = Theme.divider.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        controller?.focusPane()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyEquivalent(event) == true { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        _ = controller?.handleEscape()
    }

    override func layout() {
        super.layout()
        let horizontalInset: CGFloat = bounds.width < 220 ? 4 : 8
        let verticalInset: CGFloat = 4
        let availableWidth = max(0, bounds.width - horizontalInset * 2)
        let pillHeight = max(0, bounds.height - verticalInset * 2 - 1)
        let pillWidth = min(availableWidth, 520)
        let pillX = max(horizontalInset, ((bounds.width - pillWidth) / 2).rounded())
        pill.frame = NSRect(x: pillX, y: verticalInset, width: pillWidth, height: pillHeight)
        divider.frame = NSRect(x: 0, y: max(0, bounds.height - 1), width: bounds.width, height: 1)

        let innerPadding: CGFloat = pillWidth < 200 ? 6 : 10
        let gap: CGFloat = pillWidth < 200 ? 6 : 8
        let cancelHeight: CGFloat = min(20, max(0, pillHeight - 4))
        let naturalCancelWidth = max(48, cancelButton.intrinsicContentSize.width + 10)
        let cancelWidth = min(naturalCancelWidth, max(0, pillWidth - innerPadding * 2))
        let cancelX = max(innerPadding, pillWidth - innerPadding - cancelWidth)
        let cancelY = ((pillHeight - cancelHeight) / 2).rounded()
        cancelButton.frame = NSRect(x: cancelX, y: cancelY, width: cancelWidth, height: cancelHeight)

        let showIcon = pillWidth >= 190
        iconView.isHidden = !showIcon
        var textStartX = innerPadding
        if showIcon {
            let iconSize: CGFloat = 14
            iconView.frame = NSRect(
                x: innerPadding,
                y: ((pillHeight - iconSize) / 2).rounded(),
                width: iconSize,
                height: iconSize
            )
            textStartX = iconView.frame.maxX + gap
        }

        let labelWidth = max(0, cancelButton.frame.minX - textStartX - gap)
        let labelHeight: CGFloat = min(16, pillHeight)
        label.frame = NSRect(
            x: textStartX,
            y: ((pillHeight - labelHeight) / 2).rounded(),
            width: labelWidth,
            height: labelHeight
        )
    }

    @objc private func cancelPicking() {
        controller?.deactivate(restoringFocus: true)
    }
}

@MainActor
final class BrowserElementPickerButton: NSButton {
    weak var controller: BrowserElementPicker?

    override func mouseDown(with event: NSEvent) {
        controller?.focusPane()
        super.mouseDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        controller?.focusPane()
        return super.accessibilityPerformPress()
    }
}

enum BrowserContextMenuSelection: Equatable {
    case text(String)
    case oversized
}

@MainActor
final class BrowserSelectionDraftMenuTarget: NSObject, NSMenuItemValidation {
    private weak var webView: BrowserWebView?
    private weak var browser: BrowserTab?
    private weak var project: Project?
    private weak var manager: TerminalManager?
    private let documentRevision: UInt
    private let pageURL: URL?
    private let pageTitle: String?
    private let selection: BrowserContextMenuSelection

    init(
        webView: BrowserWebView,
        browser: BrowserTab,
        project: Project,
        manager: TerminalManager,
        selection: BrowserContextMenuSelection
    ) {
        self.webView = webView
        self.browser = browser
        self.project = project
        self.manager = manager
        documentRevision = browser.automation.documentRevision
        pageURL = webView.url
        pageTitle = webView.title
        self.selection = selection
    }

    private func currentOwner() -> (browser: BrowserTab, project: Project, manager: TerminalManager)? {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let webView,
            let browser,
            let project,
            let manager,
            !browser.isClosed,
            browser.webView === webView,
            browser.belongs(to: manager),
            browser.automation.documentRevision == documentRevision,
            webView.url == pageURL,
            let owner = (webView.superview as? BrowserWebViewContainer)?.draftOwner,
            owner.project === project,
            owner.manager === manager
        else { return nil }
        return (browser, project, manager)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        currentOwner() != nil
    }

    @objc func addSelection(_ sender: NSMenuItem) {
        guard let current = currentOwner() else { return }
        let rawText: String? =
            switch selection {
            case .text(let value): value
            case .oversized: nil
            }
        let formatted = BrowserSelectionDraftFormatter.format(
            selection: rawText,
            pageTitle: pageTitle,
            pageURL: pageURL,
            displayURL: { current.browser.displayed($0) }
        )
        AgentContextDraftController.shared.append(
            formatted.text,
            source: formatted.source,
            for: current.project,
            manager: current.manager
        )
    }
}

extension PaletteCommand {
    @MainActor
    static func browserElementPickerCommands(for manager: TerminalManager) -> [PaletteCommand] {
        guard manager.canPickBrowserElementForAgentDraft else { return [] }
        return [
            PaletteCommand(
                id: AppCommand.browserPickElementForAgentDraft.rawValue,
                verbatimTitle: AppCommand.browserPickElementForAgentDraft.title,
                systemImage: "viewfinder"
            ) {
                manager.toggleBrowserElementPickerForAgentDraft()
            }
        ]
    }
}
