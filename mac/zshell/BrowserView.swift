//
//  BrowserView.swift
//  zshell
//

import AppKit
import Combine
import ImageIO
import SwiftUI
import WebKit

private enum BrowserContextMenuSupport {
    static let messageName = "zshellContextMenuLink"
    static let script = #"""
        (() => {
          const readSelection = () => {
            const active = document.activeElement;
            if (
              active &&
              (active.tagName === "TEXTAREA" ||
                (active.tagName === "INPUT" &&
                  !/^(password|hidden|file|checkbox|radio|button|submit|reset|image)$/i.test(
                    active.type || ""
                  )))
            ) {
              const start = active.selectionStart;
              const end = active.selectionEnd;
              if (typeof start === "number" && typeof end === "number" && end > start) {
                return String(active.value || "").slice(start, end);
              }
            }
            const selection = window.getSelection();
            return selection ? selection.toString() : "";
          };
          window.addEventListener("contextmenu", event => {
            let element = event.target;
            if (element?.nodeType === Node.TEXT_NODE) {
              element = element.parentElement;
            }
            const link = element?.closest?.("a[href], area[href]");
            const rawSelection = readSelection();
            const hasSelection = rawSelection.trim().length > 0;
            const selectionOversized = hasSelection && rawSelection.length > 262144;
            window.webkit.messageHandlers.zshellContextMenuLink.postMessage({
              link: link?.href || "",
              hasSelection,
              selection: hasSelection && !selectionOversized ? rawSelection : "",
              selectionOversized,
            });
          }, true);
        })()
        """#
}

private final class BrowserContextMenuBridge: NSObject, WKScriptMessageHandler {
    weak var webView: BrowserWebView?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if let body = message.body as? [String: Any] {
            webView?.contextMenuLink = body["link"] as? String
            if body["hasSelection"] as? Bool == true {
                if body["selectionOversized"] as? Bool == true {
                    webView?.contextMenuSelection = .oversized
                } else if let text = body["selection"] as? String,
                    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    webView?.contextMenuSelection = .text(text)
                } else {
                    webView?.contextMenuSelection = nil
                }
            } else {
                webView?.contextMenuSelection = nil
            }
        } else {
            webView?.contextMenuLink = message.body as? String
            webView?.contextMenuSelection = nil
        }
    }
}

/// WKWebView subclass that reports page interaction back to the pane layout.
/// WebKit's actual first responder is a private descendant view, so observing
/// the outer SwiftUI host is not enough to keep pane focus in sync.
final class BrowserWebView: WKWebView {
    weak var browserTab: BrowserTab?
    weak var hostContainer: BrowserWebViewContainer?
    lazy var pageFind = BrowserFind(webView: self)
    lazy var elementPicker = BrowserElementPicker(webView: self)
    var onFocused: (() -> Void)?
    var onNewBrowserTab: ((String?) -> Void)?
    var onNewBrowserPane: ((String?) -> Void)?
    fileprivate var contextMenuLink: String? {
        didSet {
            guard let contextMenuLink,
                let url = URL(string: contextMenuLink),
                let scheme = url.scheme?.lowercased(),
                ["http", "https", "file"].contains(scheme)
            else {
                contextMenuLinkURL = nil
                return
            }
            contextMenuLinkURL = url
        }
    }
    var contextMenuSelection: BrowserContextMenuSelection?

    private var contextMenuLinkURL: URL?
    private static let openLinkInNewTabIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.openLinkInNewTab")
    private static let openLinkInNewPaneIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.openLinkInNewPane")
    static let addSelectionToAgentDraftIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.addSelectionToAgentDraft")
    static let pickElementForAgentDraftIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.pickElementForAgentDraft")
    static let openConsoleIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.console")
    static let addConsoleErrorsToAgentDraftIdentifier =
        NSUserInterfaceItemIdentifier("zshell.browser.addConsoleErrorsToAgentDraft")

    override func mouseDown(with event: NSEvent) {
        onFocused?()
        browserTab.map { $0.webExtensions.focused($0) }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        contextMenuLink = nil
        contextMenuSelection = nil
        onFocused?()
        browserTab.map { $0.webExtensions.focused($0) }
        super.rightMouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        browserTab.map { $0.webExtensions.move($0) }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if let browserTab { browserTab.webExtensions.menu(for: browserTab, into: menu) }
        if let linkURL = contextMenuLinkURL {
            insertLinkMenuItems(for: linkURL, into: menu)
        }
        insertAgentDraftMenuItems(into: menu)
        insertConsoleMenuItems(into: menu)
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        contextMenuLink = nil
        contextMenuSelection = nil
    }

    private func insertLinkMenuItems(for linkURL: URL, into menu: NSMenu) {
        removeDefaultOpenInNewWindow(from: menu)
        guard
            menu.items.contains(where: {
                $0.identifier == Self.openLinkInNewTabIdentifier
            }) == false
        else { return }

        let tabItem = linkMenuItem(
            String(localized: "Open Link in New Tab"),
            identifier: Self.openLinkInNewTabIdentifier,
            action: #selector(openLinkInNewTab(_:)),
            linkURL: linkURL
        )
        let paneItem = linkMenuItem(
            String(localized: "Open Link in New Pane"),
            identifier: Self.openLinkInNewPaneIdentifier,
            action: #selector(openLinkInNewPane(_:)),
            linkURL: linkURL
        )

        let insertionIndex = min(1, menu.items.count)
        menu.insertItem(tabItem, at: insertionIndex)
        menu.insertItem(paneItem, at: insertionIndex + 1)
        let separatorIndex = insertionIndex + 2
        if separatorIndex < menu.items.count,
            !menu.items[separatorIndex].isSeparatorItem
        {
            menu.insertItem(.separator(), at: separatorIndex)
        }
    }

    private func insertAgentDraftMenuItems(into menu: NSMenu) {
        menu.items.filter {
            $0.identifier == Self.addSelectionToAgentDraftIdentifier
                || $0.identifier == Self.pickElementForAgentDraftIdentifier
        }.forEach { menu.removeItem($0) }

        guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let browserTab, !browserTab.isClosed, !browserTab.isBlank,
            let container = hostContainer,
            let owner = container.draftOwner
        else { return }

        var draftItems: [NSMenuItem] = []

        if let selection = contextMenuSelection {
            let target = BrowserSelectionDraftMenuTarget(
                webView: self,
                browser: browserTab,
                project: owner.project,
                manager: owner.manager,
                selection: selection
            )
            let item = NSMenuItem(
                title: String(localized: "Add Selection to Agent Draft"),
                action: #selector(BrowserSelectionDraftMenuTarget.addSelection(_:)),
                keyEquivalent: ""
            )
            item.identifier = Self.addSelectionToAgentDraftIdentifier
            item.target = target
            item.representedObject = target
            item.isEnabled = target.validateMenuItem(item)
            draftItems.append(item)
        }

        if AppSettings.shared.isCommandEnabled(.browserPickElementForAgentDraft) {
            let pickItem = NSMenuItem(
                title: AppCommand.browserPickElementForAgentDraft.title,
                action: #selector(toggleElementPickerFromMenu(_:)),
                keyEquivalent: ""
            )
            pickItem.identifier = Self.pickElementForAgentDraftIdentifier
            pickItem.target = self
            pickItem.state = elementPicker.isActive ? .on : .off
            AppSettings.shared.applyCommandShortcut(to: pickItem, for: .browserPickElementForAgentDraft)
            pickItem.isEnabled = elementPicker.canActivate
            draftItems.append(pickItem)
        }

        guard !draftItems.isEmpty else { return }
        if let last = menu.items.last, !last.isSeparatorItem {
            menu.addItem(.separator())
        }
        for item in draftItems {
            menu.addItem(item)
        }
    }

    private func insertConsoleMenuItems(into menu: NSMenu) {
        menu.items.filter {
            $0.identifier == Self.openConsoleIdentifier
                || $0.identifier == Self.addConsoleErrorsToAgentDraftIdentifier
        }.forEach { menu.removeItem($0) }

        guard AppSettings.shared.isCommandEnabled(.browserConsole), let browserTab, !browserTab.isClosed else { return }

        var items: [NSMenuItem] = []
        let consoleItem = NSMenuItem(
            title: AppCommand.browserConsole.title,
            action: #selector(toggleConsoleFromMenu(_:)),
            keyEquivalent: ""
        )
        consoleItem.identifier = Self.openConsoleIdentifier
        consoleItem.target = self
        AppSettings.shared.applyCommandShortcut(to: consoleItem, for: .browserConsole)
        items.append(consoleItem)

        if browserTab.consoleLog.errorCount > 0,
            AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let container = hostContainer,
            let owner = container.draftOwner
        {
            let target = BrowserConsoleErrorsDraftMenuTarget(
                webView: self,
                browser: browserTab,
                project: owner.project,
                manager: owner.manager
            )
            let draftItem = NSMenuItem(
                title: String(localized: "Add Console Errors to Agent Draft"),
                action: #selector(BrowserConsoleErrorsDraftMenuTarget.addConsoleErrors(_:)),
                keyEquivalent: ""
            )
            draftItem.identifier = Self.addConsoleErrorsToAgentDraftIdentifier
            draftItem.target = target
            draftItem.representedObject = target
            draftItem.isEnabled = target.validateMenuItem(draftItem)
            items.append(draftItem)
        }

        if let last = menu.items.last, !last.isSeparatorItem {
            menu.addItem(.separator())
        }
        for item in items {
            menu.addItem(item)
        }
    }

    private func removeDefaultOpenInNewWindow(from menu: NSMenu) {
        let localizedTitle = String(localized: "Open Link in New Window")
        if let item = menu.items.first(where: {
            $0.title == localizedTitle || ($0.tag == 1 && $0.action != nil)
        }) {
            menu.removeItem(item)
        }
    }

    private func linkMenuItem(
        _ title: String,
        identifier: NSUserInterfaceItemIdentifier,
        action: Selector,
        linkURL: URL
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.identifier = identifier
        item.target = self
        item.representedObject = linkURL.absoluteString
        let command: AppCommand = identifier == Self.openLinkInNewTabIdentifier ? .newBrowserTab : .newBrowserPane
        AppSettings.shared.applyCommandShortcut(to: item, for: command)
        item.isEnabled = AppSettings.shared.isCommandEnabled(command)
        return item
    }

    @objc private func openLinkInNewTab(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.newBrowserTab) else { return }
        onNewBrowserTab?(sender.representedObject as? String)
    }

    @objc private func openLinkInNewPane(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.newBrowserPane) else { return }
        onNewBrowserPane?(sender.representedObject as? String)
    }

    @objc private func toggleElementPickerFromMenu(_ sender: NSMenuItem) {
        browserTab?.toggleElementPickerForAgentDraft()
    }

    @objc private func toggleConsoleFromMenu(_ sender: NSMenuItem) {
        browserTab?.toggleConsole()
    }

    static func defaultBrowserZoomCommand(for event: NSEvent) -> AppCommand? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.contains(.command),
            !modifiers.contains(.option),
            !modifiers.contains(.control),
            let characters = event.charactersIgnoringModifiers,
            characters.count == 1
        else { return nil }
        switch characters {
        case "=", "+":
            // Handle both unshifted ⌘= and shifted ⌘+ across keyboard layouts.
            return .browserZoomIn
        case "-":
            return modifiers.contains(.shift) ? nil : .browserZoomOut
        case "0":
            return modifiers.contains(.shift) ? nil : .browserResetZoom
        default:
            return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if elementPicker.handleKeyEquivalent(event) { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if elementPicker.handleEscape() { return }
        super.cancelOperation(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let browserTab, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self)
        else { return super.performKeyEquivalent(with: event) }
        if elementPicker.handleKeyEquivalent(event) { return true }
        if pageFind.handleKeyEquivalent(event) { return true }
        let settings = AppSettings.shared
        if settings.matches(event, command: .focusBrowserAddressBar) { browserTab.requestAddressFocus(); return true }
        if settings.matches(event, command: .browserBack) { browserTab.goBack(); return true }
        if settings.matches(event, command: .browserForward) { browserTab.goForward(); return true }
        if settings.matches(event, command: .reloadBrowser) { browserTab.reload(); return true }
        if settings.matches(event, command: .stopBrowserLoading) { browserTab.stopLoading(); return true }
        if settings.matches(event, command: .openInDefaultBrowser) { browserTab.openInDefaultBrowser(); return true }
        if settings.matches(event, command: .browserZoomIn) { browserTab.zoomIn(); return true }
        if settings.matches(event, command: .browserZoomOut) { browserTab.zoomOut(); return true }
        if settings.matches(event, command: .browserResetZoom) { browserTab.resetZoom(); return true }
        if settings.matches(event, command: .browserConsole) { browserTab.toggleConsole(); return true }
        if settings.matches(event, command: .browserViewport) { browserTab.toggleViewportPopover(); return true }
        if let zoomCommand = Self.defaultBrowserZoomCommand(for: event),
            settings.isCommandEnabled(zoomCommand),
            settings.resolvedCommandShortcut(for: zoomCommand) == nil
        {
            switch zoomCommand {
            case .browserZoomIn: browserTab.zoomIn()
            case .browserZoomOut: browserTab.zoomOut()
            case .browserResetZoom: browserTab.resetZoom()
            default: return false
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The long-lived state of one browser pane. The WKWebView belongs to the
/// model, rather than the transient SwiftUI representable, so switching tabs
/// preserves page state, history, forms, and scroll position.
@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    enum InitialFocus {
        case addressBar
        case webContent
        case none
    }

    nonisolated let id = UUID()
    static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    @Published private(set) var title = String(localized: "New Tab")
    @Published private(set) var urlString = ""
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var estimatedProgress = 0.0
    @Published private(set) var errorMessage: String?
    @Published private(set) var favicon: NSImage?
    @Published private(set) var pageZoom: Double = 1.0
    @Published private(set) var viewportState: BrowserViewportState = .responsive
    /// Incremented by the app-level Focus Address Bar command. A sequence is
    /// used instead of a Bool so repeated ⌘L presses are never coalesced.
    @Published private(set) var focusAddressRequest: UInt = 0
    /// Sequence counter so repeated Browser Console toggles are never coalesced.
    @Published private(set) var toggleConsoleRequest: UInt = 0
    /// Sequence counter so repeated Responsive Viewport toggles are never coalesced.
    @Published private(set) var toggleViewportRequest: UInt = 0
    @Published private(set) var isPreparingNavigation = false {
        didSet { isLoading = isPreparingNavigation || webView.isLoading }
    }

    /// Replaced only when a move changes the project's website data store,
    /// which WebKit fixes when a web view is created.
    private(set) var webView: BrowserWebView
    private(set) var webExtensions: BrowserWebExtensionRuntime
    let consoleLog = BrowserConsoleLog()
    let automation = BrowserAutomation()
    /// Identity of the manager currently allowed to host this web view. Moving
    /// a tab updates it before SwiftUI can reconcile either window.
    private(set) var hostManagerID: ObjectIdentifier?

    private var pageTitle: String?
    private var observations: Set<AnyCancellable> = []
    private var initialFocus: InitialFocus?
    private let contextMenuBridge = BrowserContextMenuBridge()
    private let consoleMessageBridge = BrowserConsoleMessageBridge()
    private var faviconTask: Task<Void, Never>?
    private var faviconRevision: UInt = 0
    private var contentRulesObservation: AnyCancellable?
    private(set) var remoteRouting: BrowserRemoteRouting?
    private(set) var projectID: UUID?
    private var routingObservation: AnyCancellable?
    private var navigationTask: Task<Void, Never>?
    private var navigationRevision: UInt = 0
    private var pendingURL: URL?
    private var wasWebViewLoading = false
    private var reroutedNavigation = false
    private(set) var isClosed = false

    private static let maximumFaviconBytes = BrowserFaviconDownload.maximumBytes
    /// WKWebView's default macOS user agent has no browser/version token, so
    /// some sites mistake the current WebKit engine for an obsolete browser.
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"
    private static let faviconCache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 128
        return cache
    }()
    private static let faviconCandidatesScript = #"""
        (() => {
          const score = link => {
            const sizes = Array.from(link.sizes || []);
            if (link.type === "image/svg+xml" || sizes.includes("any")) return 10000;
            return sizes.reduce((best, size) => {
              const match = size.match(/^(\d+)x(\d+)$/);
              return match
                ? Math.max(best, Math.min(Number(match[1]), Number(match[2])))
                : best;
            }, 0);
          };
          return Array.from(document.querySelectorAll("link[rel][href]"))
            .filter(link => {
              const rel = link.rel.toLowerCase();
              return rel.split(/\s+/).includes("icon")
                || rel.includes("apple-touch-icon");
            })
            .sort((a, b) => score(b) - score(a))
            .map(link => link.href);
        })()
        """#

    init(
        initialURL: String? = nil,
        initialFocus: InitialFocus = .addressBar,
        remoteRouting: BrowserRemoteRouting? = nil,
        projectID: UUID? = nil
    ) {
        self.remoteRouting = remoteRouting
        self.projectID = projectID
        webExtensions = BrowserWebExtensionStore.shared.runtime(for: remoteRouting?.dataStore ?? .default(), routing: remoteRouting)
        webView = Self.makeWebView(
            routing: remoteRouting,
            contextMenuBridge: contextMenuBridge,
            consoleBridge: consoleMessageBridge,
            extensions: webExtensions
        )
        self.initialFocus = initialFocus
        super.init()
        remoteRouting?.retain(id, projectID: projectID ?? id)
        webExtensions.register(self)
        attachWebView()

        if let initialURL, !initialURL.isEmpty {
            navigate(to: initialURL)
        }
    }

    deinit {
        faviconTask?.cancel()
        navigationTask?.cancel()
    }

    private static func makeWebView(
        routing: BrowserRemoteRouting?,
        contextMenuBridge: BrowserContextMenuBridge,
        consoleBridge: BrowserConsoleMessageBridge,
        extensions: BrowserWebExtensionRuntime
    ) -> BrowserWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = routing?.dataStore ?? .default()
        configuration.webExtensionController = extensions.controller
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = true
        // Enable WebKit's native Inspect Element developer tools without private selectors.
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let contextWorld = WKContentWorld.defaultClient
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: BrowserContextMenuSupport.script,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: contextWorld
            ))
        configuration.userContentController.add(
            contextMenuBridge,
            contentWorld: contextWorld,
            name: BrowserContextMenuSupport.messageName
        )
        // Capture main-frame console output and errors only so third-party iframes cannot evict app logs.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: BrowserConsoleLog.captureScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: .page
            ))
        configuration.userContentController.add(
            consoleBridge,
            contentWorld: .page,
            name: BrowserConsoleLog.messageName
        )
        if let routing {
            configuration.userContentController.addScriptMessageHandler(
                routing.loopbackMessageHandler(), contentWorld: .page, name: BrowserRemoteRouting.loopbackMessageName
            )
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: BrowserRemoteRouting.bridgeScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false,
                    in: .page
                ))
        }
        let webView = BrowserWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = true
        return webView
    }

    private func attachWebView() {
        AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &observations)
        observeRouting()
        webView.customUserAgent = Self.userAgent
        webView.browserTab = self
        contextMenuBridge.webView = webView
        consoleMessageBridge.browser = self
        webView.pageZoom = pageZoom
        if let size = viewportState.effectiveSize {
            webView.frame = NSRect(origin: .zero, size: size)
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        observeWebView()
        let loopbackRules = remoteRouting?.$loopbackRules.eraseToAnyPublisher() ?? Just(nil).eraseToAnyPublisher()
        contentRulesObservation = BrowserContentBlocker.shared.$ruleLists.combineLatest(loopbackRules)
            .sink { [weak self] rules, loopbackRules in
                guard let self, !self.isClosed else { return }
                let controller = self.webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                for rule in rules + [loopbackRules].compactMap({ $0 }) { controller.add(rule) }
            }
    }

    /// Moves are restricted to compatible project locations, but each remote
    /// project keeps its own site data. A browser joining another project's
    /// routing reopens its page in that project's data store, so cookies and
    /// storage follow the destination instead of the source.
    func bind(projectID: UUID, routing: BrowserRemoteRouting?) {
        let projectChanged = self.projectID != projectID
        self.projectID = projectID
        if projectChanged {
            webView.elementPicker.deactivate(restoringFocus: false)
            automation.invalidateDocument()
        }
        guard routing !== remoteRouting else {
            remoteRouting?.retain(id, projectID: projectID)
            return
        }
        let url = (pendingURL ?? webView.url).map(displayed)
        webView.pageFind.dismiss(restoringFocus: false)
        webView.elementPicker.deactivate(restoringFocus: false)
        cancelLoading()
        observations.removeAll()
        contentRulesObservation = nil
        routingObservation = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.browserTab = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        remoteRouting?.release(id)
        webExtensions.remove(self)
        remoteRouting = routing
        pendingURL = nil
        wasWebViewLoading = false
        webExtensions = BrowserWebExtensionStore.shared.runtime(for: routing?.dataStore ?? .default(), routing: routing)
        webView = Self.makeWebView(
            routing: routing,
            contextMenuBridge: contextMenuBridge,
            consoleBridge: consoleMessageBridge,
            extensions: webExtensions
        )
        webExtensions.register(self)
        routing?.retain(id, projectID: projectID)
        attachWebView()
        objectWillChange.send()
        if let url { load(URLRequest(url: url)) }
    }

    var navigationIsLoading: Bool { isPreparingNavigation || webView.isLoading }

    func transferHost(to manager: TerminalManager) {
        webView.elementPicker.deactivate(restoringFocus: false)
        automation.invalidateDocument()
        hostManagerID = ObjectIdentifier(manager)
        webExtensions.move(self)
    }

    func belongs(to manager: TerminalManager) -> Bool {
        hostManagerID == ObjectIdentifier(manager)
    }

    func performFindAction(_ action: FindAction) {
        guard !isClosed else { return }
        webView.pageFind.perform(action)
    }

    func toggleElementPickerForAgentDraft() {
        guard !isClosed, !isBlank else { return }
        webView.elementPicker.toggle()
    }

    var canZoomIn: Bool {
        guard let maxStep = Self.zoomSteps.last else { return false }
        return pageZoom < maxStep - 0.001
    }

    var canZoomOut: Bool {
        guard let minStep = Self.zoomSteps.first else { return false }
        return pageZoom > minStep + 0.001
    }

    var isZoomed: Bool {
        abs(pageZoom - 1.0) > 0.001
    }

    func zoomIn() {
        guard AppSettings.shared.isCommandEnabled(.browserZoomIn),
            let next = Self.zoomSteps.first(where: { $0 > pageZoom + 0.001 })
        else { return }
        applyPageZoom(next)
    }

    func zoomOut() {
        guard AppSettings.shared.isCommandEnabled(.browserZoomOut),
            let previous = Self.zoomSteps.last(where: { $0 < pageZoom - 0.001 })
        else { return }
        applyPageZoom(previous)
    }

    func resetZoom() {
        guard AppSettings.shared.isCommandEnabled(.browserResetZoom) else { return }
        applyPageZoom(1.0)
    }

    private func applyPageZoom(_ zoom: Double) {
        let lower = Self.zoomSteps.first ?? 0.5
        let upper = Self.zoomSteps.last ?? 3.0
        let clamped = min(upper, max(lower, zoom))
        pageZoom = clamped
        webView.pageZoom = clamped
    }

    func toggleConsole() {
        guard !isClosed, AppSettings.shared.isCommandEnabled(.browserConsole) else { return }
        toggleConsoleRequest &+= 1
    }

    var serializedViewportState: String {
        viewportState.serialized
    }

    func setViewport(_ preset: BrowserViewportPreset, landscape: Bool? = nil) {
        guard !isClosed, AppSettings.shared.isCommandEnabled(.browserViewport) else { return }
        let nextLandscape = landscape ?? (preset.isFixed ? viewportState.isLandscape : false)
        viewportState = BrowserViewportState(preset: preset, isLandscape: nextLandscape)
    }

    func rotateViewport() {
        guard !isClosed, AppSettings.shared.isCommandEnabled(.browserViewport), viewportState.isFixed else { return }
        viewportState = viewportState.rotated()
    }

    func resetViewport() {
        guard !isClosed, AppSettings.shared.isCommandEnabled(.browserViewport) else { return }
        viewportState = .responsive
    }

    /// Restores persisted viewport state without consulting UI command gates.
    func restoreViewportState(from serialized: String) {
        guard !isClosed, let restored = BrowserViewportState.deserialize(serialized) else { return }
        viewportState = restored
    }

    func toggleViewportPopover() {
        guard !isClosed, AppSettings.shared.isCommandEnabled(.browserViewport) else { return }
        toggleViewportRequest &+= 1
    }

    var snapshotURL: String? {
        pendingURL.map { displayed($0).absoluteString } ?? (urlString.isEmpty ? nil : urlString)
    }

    var shareURL: URL? {
        guard let url = webView.url,
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        else { return nil }
        return displayed(url)
    }

    var isBlank: Bool {
        urlString.isEmpty
    }

    func consumeInitialFocus() -> InitialFocus? {
        defer { initialFocus = nil }
        return initialFocus
    }

    func requestAddressFocus() {
        guard AppSettings.shared.isCommandEnabled(.focusBrowserAddressBar) else { return }
        focusAddressRequest &+= 1
    }

    func navigate(to address: String) {
        guard AppSettings.shared.isCommandEnabled(.navigateBrowser) else { return }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = Self.destination(for: trimmed) else { return }
        automation.releaseNavigationRestriction()
        load(URLRequest(url: url))
    }

    static func canSubmitAddress(in window: NSWindow?) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.navigateBrowser), let window else { return false }
        return BrowserAddressTextField.fields.allObjects.contains { $0.window === window && $0.isActivelyEditing }
    }

    static func submitAddress(in window: NSWindow?) {
        guard canSubmitAddress(in: window), let window else { return }
        BrowserAddressTextField.fields.allObjects.first { $0.window === window && $0.isActivelyEditing }?.submitAction?()
    }

    func goBack() {
        guard AppSettings.shared.isCommandEnabled(.browserBack), webView.canGoBack else { return }
        automation.releaseNavigationRestriction()
        performNavigation(to: webView.backForwardList.backItem?.url) { [webView] in webView.goBack() }
    }

    func goForward() {
        guard AppSettings.shared.isCommandEnabled(.browserForward), webView.canGoForward else { return }
        automation.releaseNavigationRestriction()
        performNavigation(to: webView.backForwardList.forwardItem?.url) { [webView] in webView.goForward() }
    }

    func reloadOrStop() {
        if navigationIsLoading {
            stopLoading()
        } else if !isBlank {
            reload()
        }
    }

    func reload() {
        guard AppSettings.shared.isCommandEnabled(.reloadBrowser), let url = pendingURL ?? webView.url else { return }
        automation.releaseNavigationRestriction()
        if pendingURL != nil {
            load(URLRequest(url: url))
        } else {
            performNavigation(to: webView.url) { [webView] in webView.reload() }
        }
    }

    func automationNavigate(_ operation: String, url: URL? = nil) {
        automation.restrictNavigation()
        automation.resetNavigationError()
        automation.invalidateDocument()
        errorMessage = nil
        switch operation {
        case "navigate": if let url { load(URLRequest(url: url)) }
        case "back": performNavigation(to: webView.backForwardList.backItem?.url) { [webView] in webView.goBack() }
        case "forward": performNavigation(to: webView.backForwardList.forwardItem?.url) { [webView] in webView.goForward() }
        case "reload":
            if let url = pendingURL {
                load(URLRequest(url: url))
            } else {
                performNavigation(to: webView.url) { [webView] in webView.reload() }
            }
        case "stop": cancelLoading()
        default: break
        }
    }

    func close() {
        isClosed = true
        webView.pageFind.dismiss(restoringFocus: false)
        webView.elementPicker.deactivate(restoringFocus: false)
        contentRulesObservation = nil
        faviconTask?.cancel()
        automation.invalidateDocument()
        cancelLoading()
        routingObservation = nil
        remoteRouting?.release(id)
        webExtensions.remove(self)
        consoleMessageBridge.browser = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: BrowserConsoleLog.messageName,
            contentWorld: .page
        )
        webView.browserTab = nil
    }

    func navigateFromExtension(_ url: URL) {
        guard !isClosed, !automation.restrictsNavigation || BrowserAutomation.isAllowedURL(url, isMainFrame: true) else { return }
        load(URLRequest(url: url))
    }

    func stopLoading() {
        guard AppSettings.shared.isCommandEnabled(.stopBrowserLoading) else { return }
        automation.releaseNavigationRestriction()
        cancelLoading()
    }

    private func cancelLoading() {
        navigationRevision &+= 1
        navigationTask?.cancel()
        navigationTask = nil
        isPreparingNavigation = false
        webView.stopLoading()
    }

    private func load(_ request: URLRequest) {
        var request = request
        if remoteRouting != nil { request.url = request.url.map(BrowserRemoteRouting.routedURL) }
        let routed = remoteRouting != nil && request.url.map(BrowserRemoteRouting.isLoopback) == true
        pendingURL = routed ? request.url : nil
        if let url = request.url { urlString = displayAddress(for: url) }
        performNavigation(to: request.url) { [webView] in webView.load(request) }
    }

    /// Only loopback targets travel over SSH; public pages load without it,
    /// even while the remote session is disconnected, but never before the
    /// loopback blocking rules are installed.
    private func performNavigation(to target: URL?, _ action: @escaping () -> WKNavigation?) {
        navigationRevision &+= 1
        navigationTask?.cancel()
        errorMessage = nil
        let forwards = target.map(BrowserRemoteRouting.isLoopback) == true
        guard let remoteRouting, forwards || remoteRouting.loopbackRules == nil else {
            isPreparingNavigation = false
            pendingURL = nil
            _ = action()
            return
        }
        let revision = navigationRevision
        isPreparingNavigation = true
        navigationTask = Task { @MainActor [weak self] in
            do {
                if forwards { try await remoteRouting.ensureConnected() } else { try await remoteRouting.ensureLoopbackRules() }
                guard let self, !self.isClosed, self.navigationRevision == revision, !Task.isCancelled else { return }
                self.isPreparingNavigation = false
                self.pendingURL = nil
                _ = action()
            } catch {
                guard let self, !self.isClosed, self.navigationRevision == revision, !Task.isCancelled else { return }
                self.isPreparingNavigation = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func observeRouting() {
        routingObservation = remoteRouting?.$state.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, !self.isClosed else { return }
                switch state {
                case .unavailable:
                    self.invalidateLoopbackRouting()
                    // A public page needs no forwarding, so it keeps running.
                    guard let url = self.pendingURL ?? self.webView.url,
                        BrowserRemoteRouting.isLoopback(url)
                    else { return }
                    self.cancelLoading()
                    self.errorMessage = String(localized: "Reconnect the remote session to preview localhost.")
                case .idle:
                    self.invalidateLoopbackRouting()
                    if let url = self.pendingURL ?? self.webView.url, BrowserRemoteRouting.isLoopback(url) {
                        self.load(URLRequest(url: url))
                    }
                case .connecting, .connected, .failed: break
                }
            }
    }

    private func invalidateLoopbackRouting() {
        guard webView.url != nil, let remoteRouting else { return }
        webView.evaluateJavaScript(remoteRouting.loopbackInvalidationScript, completionHandler: nil)
    }

    func openInDefaultBrowser() {
        guard AppSettings.shared.isCommandEnabled(.openInDefaultBrowser), let shareURL else { return }
        NSWorkspace.shared.open(shareURL)
    }

    private func observeWebView() {
        webView.publisher(for: \.title, options: [.initial, .new])
            .sink { [weak self] title in
                self?.pageTitle = title
                self?.refreshTitle()
                self.map { $0.webExtensions.changed($0, properties: .title) }
            }
            .store(in: &observations)

        webView.publisher(for: \.url, options: [.initial, .new])
            .sink { [weak self] url in
                guard let self else { return }
                if self.pendingURL == nil { self.urlString = self.displayAddress(for: url) }
                self.refreshTitle()
                self.webExtensions.changed(self, properties: .URL)
            }
            .store(in: &observations)

        webView.publisher(for: \.canGoBack, options: [.initial, .new])
            .sink { [weak self] in self?.canGoBack = $0 }
            .store(in: &observations)

        webView.publisher(for: \.canGoForward, options: [.initial, .new])
            .sink { [weak self] in self?.canGoForward = $0 }
            .store(in: &observations)

        webView.publisher(for: \.isLoading, options: [.initial, .new])
            .sink { [weak self] isLoading in
                guard let self else { return }
                let startedLoading = isLoading && !self.wasWebViewLoading
                self.wasWebViewLoading = isLoading
                self.isLoading = isLoading || self.isPreparingNavigation
                self.webExtensions.changed(self, properties: .loading)
                if startedLoading {
                    self.prepareForFaviconNavigation()
                } else if !isLoading, self.webView.url != nil {
                    self.loadFavicon()
                }
            }
            .store(in: &observations)

        webView.publisher(for: \.estimatedProgress, options: [.initial, .new])
            .sink { [weak self] in self?.estimatedProgress = $0 }
            .store(in: &observations)
    }

    private func refreshTitle() {
        if let pageTitle = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
            !pageTitle.isEmpty
        {
            title = pageTitle
        } else if let host = webView.url.map(displayed)?.host, !host.isEmpty {
            title = host
        } else {
            title = String(localized: "New Tab")
        }
    }

    private func displayAddress(for url: URL?) -> String {
        guard let url,
            url.absoluteString != "about:blank",
            url.scheme != nil
        else { return "" }
        return displayed(url).absoluteString
    }

    func displayed(_ url: URL) -> URL {
        remoteRouting == nil ? url : BrowserRemoteRouting.displayURL(url)
    }

    /// Turns the Safari-style combined address/search field into a request.
    /// Explicit URLs are preserved, likely hostnames gain a scheme, and
    /// everything else becomes a web search.
    private static func destination(for input: String) -> URL? {
        let lowercased = input.lowercased()
        let explicitPrefixes = [
            "http://", "https://", "file://", "about:", "data:",
        ]
        if explicitPrefixes.contains(where: lowercased.hasPrefix) {
            return urlAllowingSpaces(input)
        }

        if !input.contains(where: \.isWhitespace), looksLikeHost(input) {
            let host = host(in: input).lowercased()
            let useHTTP =
                host == "localhost" || host.hasSuffix(".localhost")
                || host.hasSuffix(".local")
                || isIPv4(host)
                || host.hasPrefix("[::")
                || hasExplicitPort(input)
            return urlAllowingSpaces("\(useHTTP ? "http" : "https")://\(input)")
        }

        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: input)]
        return components?.url
    }

    private static func looksLikeHost(_ input: String) -> Bool {
        let host = host(in: input)
        if host.caseInsensitiveCompare("localhost") == .orderedSame { return true }
        if host.hasPrefix("[") && host.contains("]") { return true }
        if host.contains(".") { return true }
        return hasExplicitPort(input)
    }

    private static func host(in input: String) -> String {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["),
            let bracket = authority.firstIndex(of: "]")
        {
            return String(authority[...bracket])
        }
        return authority.split(separator: ":", maxSplits: 1).first.map(String.init)
            ?? authority
    }

    private static func isIPv4(_ host: String) -> Bool {
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4
            && components.allSatisfy {
                guard let octet = Int($0) else { return false }
                return (0 ... 255).contains(octet)
            }
    }

    private static func hasExplicitPort(_ input: String) -> Bool {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["),
            let bracket = authority.firstIndex(of: "]")
        {
            let remainder = authority[authority.index(after: bracket)...]
            return remainder.first == ":" && Int(remainder.dropFirst()) != nil
        }
        guard let colon = authority.lastIndex(of: ":") else { return false }
        return Int(authority[authority.index(after: colon)...]) != nil
    }

    private static func urlAllowingSpaces(_ string: String) -> URL? {
        if let url = URL(string: string) { return url }
        return string.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
            .flatMap(URL.init(string:))
    }

    // MARK: - WKNavigationDelegate

    private func prepareForFaviconNavigation() {
        errorMessage = nil
        faviconRevision &+= 1
        faviconTask?.cancel()
        faviconTask = nil
        favicon = nil
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        showNavigationError(error)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        showNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.webView.pageFind.dismiss(restoringFocus: false)
        self.webView.elementPicker.deactivate(restoringFocus: false)
        consoleLog.clear()
        automation.invalidateDocument()
        errorMessage = String(localized: "The webpage stopped responding.")
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        self.webView.pageFind.dismiss(restoringFocus: false)
        self.webView.elementPicker.deactivate(restoringFocus: false)
        consoleLog.clear()
        automation.invalidateDocument()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url,
            let scheme = url.scheme?.lowercased()
        else {
            decisionHandler(.allow)
            return
        }
        if automation.restrictsNavigation,
            (!BrowserAutomation.isAllowedURL(
                url, isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true
            ) || navigationAction.shouldPerformDownload)
        {
            automation.rejectNavigation()
            decisionHandler(.cancel)
            return
        }
        if remoteRouting != nil, BrowserRemoteRouting.isDirectLoopback(url) {
            decisionHandler(.cancel)
            let routed = BrowserRemoteRouting.routedURL(url)
            if navigationAction.targetFrame?.isMainFrame == true, routed != url {
                reroutedNavigation = true
                load(navigationAction.request)
            }
            return
        }
        let handledSchemes = ["http", "https", "file", "about", "data", "blob"]
        if handledSchemes.contains(scheme) {
            decisionHandler(.allow)
        } else {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition =
            (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if automation.restrictsNavigation,
            (!navigationResponse.canShowMIMEType || disposition.hasPrefix("attachment"))
        {
            automation.rejectNavigation()
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard remoteRouting != nil else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        BrowserRemoteRouting.evaluateLoopbackTrust(challenge) { credential in
            completionHandler(credential == nil ? .performDefaultHandling : .useCredential, credential)
        }
    }

    private func showNavigationError(_ error: any Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        // Cancelling a loopback redirect to reload it through the alias.
        if reroutedNavigation, nsError.domain == "WebKitErrorDomain", nsError.code == 102 {
            reroutedNavigation = false
            return
        }
        errorMessage = nsError.localizedDescription
    }

    private func loadFavicon() {
        faviconTask?.cancel()
        let revision = faviconRevision
        faviconTask = Task { @MainActor [weak self] in
            guard let webView = self?.webView,
                let pageURL = webView.url
            else { return }

            let result = try? await webView.evaluateJavaScript(
                Self.faviconCandidatesScript
            )
            let declared = result as? [String] ?? []
            var candidates = declared.compactMap {
                URL(string: $0, relativeTo: pageURL)?.absoluteURL
            }
            if let conventional = URL(
                string: "/favicon.ico",
                relativeTo: pageURL
            )?.absoluteURL {
                candidates.append(conventional)
            }

            var seen = Set<String>()
            for candidate in candidates where seen.insert(candidate.absoluteString).inserted {
                guard !Task.isCancelled else { return }

                if self?.remoteRouting == nil, candidate.scheme?.lowercased() != "data",
                    let cached = Self.faviconCache.object(
                        forKey: candidate as NSURL
                    )
                {
                    guard let self, self.faviconRevision == revision else { return }
                    self.favicon = cached
                    return
                }

                guard let data = await Self.faviconData(from: candidate, routing: self?.remoteRouting),
                    !Task.isCancelled,
                    let image = Self.faviconImage(from: data)
                else { continue }

                if self?.remoteRouting == nil, candidate.scheme?.lowercased() != "data" {
                    Self.faviconCache.setObject(
                        image,
                        forKey: candidate as NSURL,
                        cost: data.count
                    )
                }
                guard let self, self.faviconRevision == revision else { return }
                self.favicon = image
                return
            }
        }
    }

    private static func faviconData(from url: URL, routing: BrowserRemoteRouting?) async -> Data? {
        switch url.scheme?.lowercased() {
        case "data":
            return faviconData(fromDataURL: url)
        case "http", "https":
            var request = URLRequest(
                url: url,
                cachePolicy: .returnCacheDataElseLoad,
                timeoutInterval: 10
            )
            request.setValue(
                "image/avif,image/webp,image/svg+xml,image/*,*/*;q=0.8",
                forHTTPHeaderField: "Accept"
            )
            let result: (Data, URLResponse)?
            if let routing {
                result = try? await routing.faviconData(for: request)
            } else {
                result = try? await BrowserFaviconDownload.data(for: request, session: .shared)
            }
            guard let (data, response) = result,
                let response = response as? HTTPURLResponse,
                (200 ..< 300).contains(response.statusCode),
                data.count <= maximumFaviconBytes
            else { return nil }
            return data
        default:
            return nil
        }
    }

    private static func faviconData(fromDataURL url: URL) -> Data? {
        let value = url.absoluteString
        guard let comma = value.firstIndex(of: ",") else { return nil }
        let metadata = value[..<comma].lowercased()
        let payload = String(value[value.index(after: comma)...])
        let data: Data?
        if metadata.hasSuffix(";base64") {
            data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        } else {
            data = payload.removingPercentEncoding?.data(using: .utf8)
        }
        guard let data, data.count <= maximumFaviconBytes else { return nil }
        return data
    }

    /// Decode remote artwork into one bounded bitmap before publishing it.
    /// A page-controlled SVG or unusually large raster should never make a
    /// tiny tab icon allocate at its source dimensions.
    private static func faviconImage(from data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        guard
            let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            )
        else { return nil }
        let favicon = NSImage(
            cgImage: image,
            size: NSSize(width: image.width, height: image.height)
        )
        favicon.isTemplate = false
        return favicon
    }

    // MARK: - WKUIDelegate

    /// Keep target=_blank links inside this browser tab. Zshell has an explicit
    /// tab command, so webpages should not create detached, chrome-less
    /// WKWebView windows.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            load(navigationAction.request)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = webView.title ?? String(localized: "Webpage")
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        present(alert, for: webView) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = webView.title ?? String(localized: "Webpage")
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        present(alert, for: webView) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = webView.title ?? String(localized: "Webpage")
        alert.informativeText = prompt
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        present(alert, for: webView) { response in
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    private func present(
        _ alert: NSAlert,
        for webView: WKWebView,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        guard let window = AppWindowPresentation.hostWindow(relativeTo: webView.window) else {
            completion(.cancel)
            return
        }
        alert.beginSheetModal(for: window, completionHandler: completion)
    }
}

/// A browser identity icon that observes favicon arrival independently of the
/// pane/tab container rendering it.
struct BrowserFaviconView: View {
    @ObservedObject var browser: BrowserTab
    let size: CGFloat
    var fallbackSystemImage = "globe"

    @ViewBuilder
    var body: some View {
        if let favicon = browser.favicon {
            Image(nsImage: favicon)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: max(1.5, size * 0.18),
                        style: .continuous
                    ))
        } else {
            Image(systemName: fallbackSystemImage)
                .frame(width: size, height: size)
        }
    }
}

/// Browser content and native navigation chrome. The toolbar stays in SwiftUI
/// so it follows Zshell's appearance while the page remains a real WKWebView.
struct BrowserView: View {
    let manager: TerminalManager
    @ObservedObject var browser: BrowserTab
    let isFocused: Bool
    let onFocused: () -> Void
    let onNewBrowserTab: (String?) -> Void
    let onNewBrowserPane: (String?) -> Void

    @ObservedObject private var themeChanges = Theme.changes
    @State private var address = ""
    @State private var addressFocused = false
    @State private var addressFocusRequest: UInt = 0
    @State private var webContentFocusRequest: UInt = 0

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack {
                BrowserWebViewRepresentable(
                    manager: manager,
                    browser: browser,
                    onFocused: onFocused,
                    onNewBrowserTab: onNewBrowserTab,
                    onNewBrowserPane: onNewBrowserPane,
                    focusRequest: webContentFocusRequest
                )

                if browser.isBlank {
                    Color(nsColor: Theme.background)
                        .overlay {
                            Image(systemName: "globe")
                                .font(.system(size: 34, weight: .ultraLight))
                                .foregroundStyle(.tertiary)
                        }
                        .allowsHitTesting(false)
                }

                if let errorMessage = browser.errorMessage {
                    errorState(errorMessage)
                }
            }
            .overlay(alignment: .top) {
                progress
            }
        }
        .background(Color(nsColor: Theme.background))
        .onAppear {
            address = browser.urlString
        }
        .task(id: browser.id) {
            // A split can transiently mount this view while the grid settles.
            // SwiftUI cancels this task if that mount is discarded, preserving
            // the one-shot request for the stable browser view.
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            let initialFocus = browser.consumeInitialFocus()
            guard isFocused else { return }
            applyFocus(initialFocus ?? currentFocusStrategy)
        }
        .onChange(of: isFocused) { _, focused in
            guard focused else { return }
            applyFocus(currentFocusStrategy)
        }
        .onChange(of: browser.urlString) { _, value in
            if !addressFocused {
                address = value
            }
        }
        .onChange(of: browser.focusAddressRequest) {
            focusAddressField()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                toolbarButton(
                    "chevron.left",
                    help: String(localized: "Back"),
                    disabled: !browser.canGoBack || !AppSettings.shared.isCommandEnabled(.browserBack),
                    action: browser.goBack
                )
                toolbarButton(
                    "chevron.right",
                    help: String(localized: "Forward"),
                    disabled: !browser.canGoForward || !AppSettings.shared.isCommandEnabled(.browserForward),
                    action: browser.goForward
                )
                toolbarButton(
                    browser.isLoading ? "xmark" : "arrow.clockwise",
                    help: browser.isLoading
                        ? String(localized: "Stop")
                        : String(localized: "Reload Page (⌘R)"),
                    disabled: (browser.isLoading
                        ? !AppSettings.shared.isCommandEnabled(.stopBrowserLoading)
                        : !AppSettings.shared.isCommandEnabled(.reloadBrowser)) || (browser.isBlank && !browser.isLoading),
                    action: browser.reloadOrStop
                )
            }
            .frame(width: 94, alignment: .leading)

            Spacer(minLength: 0)
            addressField
                .frame(maxWidth: 720)
            Spacer(minLength: 0)

            BrowserToolbarControlsView(
                manager: manager,
                browser: browser,
                onFocused: onFocused
            )
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .background(Color(nsColor: Theme.background))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: Theme.divider))
                .frame(height: 1)
        }
    }

    private var addressField: some View {
        HStack(spacing: 7) {
            Image(systemName: addressIcon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 12)
                .accessibilityHidden(true)

            BrowserAddressField(
                text: $address,
                focusRequest: addressFocusRequest,
                onFocus: {
                    addressFocused = true
                    onFocused()
                },
                onBlur: {
                    addressFocused = false
                },
                onSubmit: {
                    browser.navigate(to: address)
                },
                onCancel: {
                    address = browser.urlString
                }
            )
            .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(addressFocused ? 0.09 : 0.065))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    addressFocused
                        ? Color(nsColor: Theme.accent).opacity(0.65)
                        : Color.primary.opacity(0.08),
                    lineWidth: addressFocused ? 1.5 : 1
                )
        )
    }

    private var addressIcon: String {
        if browser.isBlank { return "magnifyingglass" }
        guard let url = browser.webView.url else { return "magnifyingglass" }
        switch url.scheme?.lowercased() {
        case "https": return "lock.fill"
        case "http": return "globe"
        default: return "doc"
        }
    }

    @ViewBuilder
    private var progress: some View {
        if browser.isLoading {
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color(nsColor: Theme.accent))
                    .frame(
                        width: geometry.size.width
                            * max(0.04, min(1, browser.estimatedProgress))
                    )
            }
            .frame(height: 2)
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    private func toolbarButton(
        _ systemImage: String,
        help: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            onFocused()
            action()
        } label: {
            toolbarIcon(systemImage)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }

    private func toolbarIcon(
        _ systemImage: String,
        opticalYOffset: CGFloat = 0
    ) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 12, weight: .medium))
            .offset(y: opticalYOffset)
            .frame(width: 28, height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text("This webpage couldn’t be loaded.")
                .font(.headline)
            Text(verbatim: message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            Button("Try Again") {
                browser.reload()
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Theme.background))
    }

    private func focusAddressField() {
        addressFocusRequest &+= 1
    }

    private var currentFocusStrategy: BrowserTab.InitialFocus {
        browser.isBlank ? .addressBar : .webContent
    }

    private func applyFocus(_ strategy: BrowserTab.InitialFocus) {
        switch strategy {
        case .addressBar:
            focusAddressField()
        case .webContent:
            webContentFocusRequest &+= 1
        case .none:
            break
        }
    }
}

/// NSTextField owns a private field editor while it is active. Selecting from a
/// SwiftUI focus callback happens during mouse-down, then that editor collapses
/// the selection again on mouse-up. Consume the inactive field's first click
/// and select through the native editor; subsequent clicks can place the caret.
private final class BrowserAddressTextField: NSTextField {
    static let fields = NSHashTable<BrowserAddressTextField>.weakObjects()
    var isActivelyEditing = false
    var submitAction: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isActivelyEditing, AppSettings.shared.matches(event, command: .navigateBrowser) else {
            return super.performKeyEquivalent(with: event)
        }
        submitAction?()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard isActivelyEditing else {
            selectText(nil)
            return
        }
        super.mouseDown(with: event)
    }

    @discardableResult
    func focusAndSelectAll() -> Bool {
        guard let window, window.makeFirstResponder(self) else {
            return false
        }
        selectText(nil)
        return true
    }
}

private struct BrowserAddressField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UInt
    let onFocus: () -> Void
    let onBlur: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            focusRequest: focusRequest,
            onFocus: onFocus,
            onBlur: onBlur,
            onSubmit: onSubmit,
            onCancel: onCancel
        )
    }

    func makeNSView(context: Context) -> BrowserAddressTextField {
        let field = BrowserAddressTextField()
        BrowserAddressTextField.fields.add(field)
        field.delegate = context.coordinator
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12.5)
        field.textColor = .labelColor
        field.placeholderString = String(localized: "Search or enter website name")
        field.lineBreakMode = .byTruncatingMiddle
        field.usesSingleLineMode = true
        field.setAccessibilityLabel(String(localized: "Search or enter website name"))
        return field
    }

    func updateNSView(_ field: BrowserAddressTextField, context: Context) {
        context.coordinator.update(from: self)
        field.submitAction = { [weak field, weak coordinator = context.coordinator] in
            guard let field else { return }
            coordinator?.submit(field)
        }
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.string = text
        }
        guard focusRequest != context.coordinator.handledFocusRequest else { return }
        context.coordinator.handledFocusRequest = focusRequest
        context.coordinator.focus(field)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var handledFocusRequest: UInt?
        private var onFocus: () -> Void
        private var onBlur: () -> Void
        private var onSubmit: () -> Void
        private var onCancel: () -> Void

        init(
            text: Binding<String>,
            focusRequest: UInt,
            onFocus: @escaping () -> Void,
            onBlur: @escaping () -> Void,
            onSubmit: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.text = text
            // onAppear may issue the initial request before SwiftUI creates
            // this coordinator. A nonzero value is pending in that case.
            handledFocusRequest = focusRequest == 0 ? 0 : nil
            self.onFocus = onFocus
            self.onBlur = onBlur
            self.onSubmit = onSubmit
            self.onCancel = onCancel
        }

        func update(from field: BrowserAddressField) {
            text = field.$text
            onFocus = field.onFocus
            onBlur = field.onBlur
            onSubmit = field.onSubmit
            onCancel = field.onCancel
        }

        func focus(_ field: BrowserAddressTextField) {
            // A newly inserted split can update before AppKit has attached its
            // field to the window. Keep the one-shot request alive briefly.
            focus(field, attemptsRemaining: 6)
        }

        private func focus(
            _ field: BrowserAddressTextField,
            attemptsRemaining: Int
        ) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field else { return }
                if field.focusAndSelectAll() { return }
                guard attemptsRemaining > 1 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.focus(
                        field,
                        attemptsRemaining: attemptsRemaining - 1
                    )
                }
            }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? BrowserAddressTextField)?.isActivelyEditing = true
            onFocus()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? BrowserAddressTextField)?.isActivelyEditing = false
            onBlur()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func submit(_ field: BrowserAddressTextField) {
            guard AppSettings.shared.isCommandEnabled(.navigateBrowser) else { return }
            text.wrappedValue = field.currentEditor()?.string ?? field.stringValue
            onSubmit()
            field.window?.makeFirstResponder(nil)
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                guard AppSettings.shared.isCommandEnabled(.navigateBrowser) else { return true }
                text.wrappedValue = textView.string
                onSubmit()
                control.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                onCancel()
                control.window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }
    }
}

private struct BrowserToolbarControlsView: NSViewRepresentable {
    let manager: TerminalManager
    let browser: BrowserTab
    let onFocused: () -> Void

    func makeNSView(context: Context) -> BrowserToolbarControlsNSView {
        let view = BrowserToolbarControlsNSView(frame: .zero)
        view.update(browser: browser, manager: manager, onFocused: onFocused)
        return view
    }

    func updateNSView(_ view: BrowserToolbarControlsNSView, context: Context) {
        view.update(browser: browser, manager: manager, onFocused: onFocused)
    }

    static func dismantleNSView(_ view: BrowserToolbarControlsNSView, coordinator: ()) {
        view.tearDown()
    }
}

private struct BrowserWebViewRepresentable: NSViewRepresentable {
    let manager: TerminalManager
    @ObservedObject var browser: BrowserTab
    let onFocused: () -> Void
    let onNewBrowserTab: (String?) -> Void
    let onNewBrowserPane: (String?) -> Void
    let focusRequest: UInt

    func makeCoordinator() -> Coordinator {
        Coordinator(
            manager: manager,
            browser: browser,
            handledFocusRequest: focusRequest
        )
    }

    func makeNSView(context: Context) -> BrowserWebViewContainer {
        let container = BrowserWebViewContainer()
        container.manager = manager
        guard browser.belongs(to: manager) else { return container }
        container.mount(browser.webView)
        updateCallbacks()
        return container
    }

    func updateNSView(_ container: BrowserWebViewContainer, context: Context) {
        container.manager = manager
        guard browser.belongs(to: manager) else {
            container.releaseWebView(browser.webView)
            return
        }
        if container.webView !== browser.webView {
            container.mount(browser.webView)
        }
        updateCallbacks()
        guard focusRequest != context.coordinator.handledFocusRequest else {
            return
        }
        context.coordinator.handledFocusRequest = focusRequest
        context.coordinator.focus(browser.webView, in: container)
    }

    private func updateCallbacks() {
        browser.webView.onFocused = onFocused
        browser.webView.onNewBrowserTab = onNewBrowserTab
        browser.webView.onNewBrowserPane = onNewBrowserPane
    }

    static func dismantleNSView(
        _ container: BrowserWebViewContainer,
        coordinator: Coordinator
    ) {
        guard let webView = container.webView,
            webView.hostContainer === container
        else {
            if let webView = container.webView {
                container.releaseWebView(webView)
            }
            return
        }
        webView.onFocused = nil
        webView.onNewBrowserTab = nil
        webView.onNewBrowserPane = nil
        container.releaseWebView(webView)
    }

    final class Coordinator {
        weak var manager: TerminalManager?
        weak var browser: BrowserTab?
        var handledFocusRequest: UInt?

        init(
            manager: TerminalManager,
            browser: BrowserTab,
            handledFocusRequest: UInt
        ) {
            self.manager = manager
            self.browser = browser
            // Preserve a request issued before the representable was mounted.
            self.handledFocusRequest =
                handledFocusRequest == 0
                ? 0
                : nil
        }

        func focus(_ webView: BrowserWebView, in container: BrowserWebViewContainer) {
            // Split insertion can race the AppKit attachment just like the
            // address field; retry only until WebKit accepts first responder.
            focus(webView, in: container, attemptsRemaining: 6)
        }

        private func focus(
            _ webView: BrowserWebView,
            in container: BrowserWebViewContainer,
            attemptsRemaining: Int
        ) {
            DispatchQueue.main.async { [weak self, weak webView, weak container] in
                guard let self,
                    let manager = self.manager,
                    let browser = self.browser,
                    let webView,
                    let container,
                    browser.belongs(to: manager),
                    container.webView === webView,
                    webView.hostContainer === container
                else { return }
                if webView.pageFind.hasFieldFocus { return }
                if let window = webView.window,
                    window.makeFirstResponder(webView)
                {
                    return
                }
                guard attemptsRemaining > 1 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.focus(
                        webView,
                        in: container,
                        attemptsRemaining: attemptsRemaining - 1
                    )
                }
            }
        }
    }
}

@MainActor
final class BrowserWebViewContainer: NSView {
    private static let findBarHeight: CGFloat = 34
    private static let viewportCanvasPadding: CGFloat = 16

    weak var webView: BrowserWebView?
    weak var manager: TerminalManager?
    private var webViewConstraints: [NSLayoutConstraint] = []
    private var webViewTop: NSLayoutConstraint?
    private var viewportScrollView: NSScrollView?
    private var viewportCanvasView: BrowserViewportCanvasView?
    private var viewportBorderView: NSView?
    private var activeViewportState: BrowserViewportState = .responsive
    private var viewportObservation: AnyCancellable?
    private var themeObservation: AnyCancellable?

    var isFixedViewportActive: Bool {
        viewportScrollView != nil && activeViewportState.isFixed
    }

    var isFindTarget: Bool {
        guard let manager, let webView, let browser = webView.browserTab, !browser.isClosed,
            browser.belongs(to: manager), window != nil, !isHiddenOrHasHiddenAncestor,
            case .browser(let focused)? = manager.selectedProject?.focusedContent
        else { return false }
        return focused === browser && browser.webView === webView
    }

    /// Validates that the browser pane is currently owned by the resolved
    /// project and window manager so stale or transferred panes cannot append
    /// into the wrong project's draft.
    var draftOwner: (project: Project, manager: TerminalManager)? {
        guard let manager, let webView, let browser = webView.browserTab, !browser.isClosed,
            browser.belongs(to: manager), browser.webView === webView,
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

    var isPickerTarget: Bool {
        guard isFindTarget, let browser = webView?.browserTab, !browser.isBlank, draftOwner != nil else { return false }
        return true
    }

    private var topBarsHeight: CGFloat {
        var height: CGFloat = 0
        if let findBar = webView?.pageFind.bar, findBar.superview === self {
            height += Self.findBarHeight
        }
        if let pickerBar = webView?.elementPicker.bar, pickerBar.superview === self {
            height += BrowserElementPickerBar.height
        }
        return height
    }

    func showFindBar(_ bar: NSView, visible: Bool) {
        updateTopBar(bar, visible: visible)
    }

    func showElementPickerBar(_ bar: NSView, visible: Bool) {
        updateTopBar(bar, visible: visible)
    }

    private func updateTopBar(_ bar: NSView, visible: Bool) {
        if visible {
            if bar.superview !== self { addSubview(bar) }
            bar.isHidden = false
        } else {
            bar.removeFromSuperview()
        }
        webViewTop?.constant = topBarsHeight
        needsLayout = true
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshViewportAppearance()
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        if let bar = webView?.pageFind.bar, bar.superview === self {
            bar.frame = NSRect(x: 0, y: y, width: bounds.width, height: Self.findBarHeight)
            y += Self.findBarHeight
        }
        if let bar = webView?.elementPicker.bar, bar.superview === self {
            bar.frame = NSRect(x: 0, y: y, width: bounds.width, height: BrowserElementPickerBar.height)
            y += BrowserElementPickerBar.height
        }
        if let scrollView = viewportScrollView, let fixedSize = activeViewportState.effectiveSize {
            scrollView.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
            layoutViewportCanvas(size: fixedSize)
        }
    }

    func mount(_ webView: BrowserWebView) {
        if let previous = self.webView {
            previous.pageFind.detach(from: self)
            previous.elementPicker.detach(from: self)
            if previous.hostContainer === self {
                previous.hostContainer = nil
            }
        }
        viewportObservation = nil
        tearDownViewportCanvas(reparenting: nil)
        NSLayoutConstraint.deactivate(webViewConstraints)
        webViewConstraints.removeAll()
        webViewTop = nil
        self.webView = webView
        webView.hostContainer = self
        activeViewportState = webView.browserTab?.viewportState ?? .responsive
        applyViewportState(activeViewportState, resetScrollOrigin: false)
        webView.pageFind.attach(to: self)
        webView.elementPicker.attach(to: self)

        if let browser = webView.browserTab {
            viewportObservation = browser.$viewportState.receive(on: DispatchQueue.main).sink { [weak self] state in
                guard let self, self.webView === webView else { return }
                let sizeChanged = self.activeViewportState.effectiveSize != state.effectiveSize
                self.activeViewportState = state
                self.applyViewportState(state, resetScrollOrigin: sizeChanged)
            }
        }
        if themeObservation == nil {
            themeObservation = Theme.changes.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refreshViewportAppearance()
            }
        }
    }

    func releaseWebView(_ requested: BrowserWebView) {
        guard webView === requested else { return }
        viewportObservation = nil
        requested.pageFind.detach(from: self)
        requested.elementPicker.detach(from: self)
        if requested.hostContainer === self {
            requested.hostContainer = nil
        }
        tearDownViewportCanvas(reparenting: nil)
        NSLayoutConstraint.deactivate(webViewConstraints)
        webViewConstraints.removeAll()
        webViewTop = nil
        webView = nil
        activeViewportState = .responsive
    }

    private func applyViewportState(_ state: BrowserViewportState, resetScrollOrigin: Bool) {
        guard let webView else { return }
        let wasFocused = (window?.firstResponder as? NSView)?.isDescendant(of: webView) == true

        if let fixedSize = state.effectiveSize {
            if viewportScrollView == nil {
                NSLayoutConstraint.deactivate(webViewConstraints)
                webViewConstraints.removeAll()
                webViewTop = nil
                webView.removeFromSuperview()

                let scrollView = NSScrollView(
                    frame: NSRect(x: 0, y: topBarsHeight, width: bounds.width, height: max(0, bounds.height - topBarsHeight)))
                scrollView.borderType = .noBorder
                scrollView.drawsBackground = true
                scrollView.hasHorizontalScroller = true
                scrollView.hasVerticalScroller = true
                scrollView.autohidesScrollers = true
                scrollView.allowsMagnification = false
                scrollView.horizontalScrollElasticity = .none
                scrollView.verticalScrollElasticity = .none

                let canvas = BrowserViewportCanvasView(frame: scrollView.bounds)
                canvas.onBackgroundClicked = { [weak webView] in webView?.onFocused?() }

                let borderView = NSView(frame: .zero)
                borderView.wantsLayer = true
                borderView.layer?.borderWidth = 1
                canvas.addSubview(borderView)

                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = []
                canvas.addSubview(webView)
                scrollView.documentView = canvas
                addSubview(
                    scrollView, positioned: .below,
                    relativeTo: subviews.first(where: { $0 === webView.pageFind.bar || $0 === webView.elementPicker.bar }))

                viewportScrollView = scrollView
                viewportCanvasView = canvas
                viewportBorderView = borderView
                refreshViewportAppearance()
            } else if webView.superview !== viewportCanvasView, let canvas = viewportCanvasView {
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = []
                canvas.addSubview(webView)
            }
            if let scrollView = viewportScrollView {
                scrollView.frame = NSRect(x: 0, y: topBarsHeight, width: bounds.width, height: max(0, bounds.height - topBarsHeight))
                layoutViewportCanvas(size: fixedSize)
                if resetScrollOrigin {
                    scrollView.contentView.scroll(to: .zero)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        } else {
            tearDownViewportCanvas(reparenting: nil)
            if webView.superview !== self {
                webView.removeFromSuperview()
                webView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(
                    webView, positioned: .below,
                    relativeTo: subviews.first(where: { $0 === webView.pageFind.bar || $0 === webView.elementPicker.bar }))
            } else {
                webView.translatesAutoresizingMaskIntoConstraints = false
            }
            if webViewConstraints.isEmpty {
                let top = webView.topAnchor.constraint(equalTo: topAnchor, constant: topBarsHeight)
                webViewTop = top
                webViewConstraints = [
                    webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                    top,
                    webView.bottomAnchor.constraint(equalTo: bottomAnchor),
                ]
                NSLayoutConstraint.activate(webViewConstraints)
            } else {
                webViewTop?.constant = topBarsHeight
            }
        }

        needsLayout = true
        layoutSubtreeIfNeeded()
        if wasFocused, let window {
            window.makeFirstResponder(webView)
        }
    }

    private func layoutViewportCanvas(size fixedSize: CGSize) {
        guard let scrollView = viewportScrollView,
            let canvas = viewportCanvasView,
            let borderView = viewportBorderView,
            let webView
        else { return }
        let padding = Self.viewportCanvasPadding
        let visibleSize = scrollView.bounds.size
        let canvasWidth = max(visibleSize.width, fixedSize.width + padding * 2)
        let canvasHeight = max(visibleSize.height, fixedSize.height + padding * 2)
        let originX = floor((canvasWidth - fixedSize.width) / 2)
        let originY = floor((canvasHeight - fixedSize.height) / 2)
        canvas.frame = NSRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        let webFrame = NSRect(x: originX, y: originY, width: fixedSize.width, height: fixedSize.height)
        if webView.frame != webFrame {
            webView.frame = webFrame
        }
        let borderFrame = webFrame.insetBy(dx: -1, dy: -1)
        if borderView.frame != borderFrame {
            borderView.frame = borderFrame
        }
    }

    private func tearDownViewportCanvas(reparenting target: NSView?) {
        guard let scrollView = viewportScrollView else { return }
        if let webView, webView.superview === viewportCanvasView {
            webView.removeFromSuperview()
            if let target {
                target.addSubview(webView)
            }
        }
        scrollView.documentView = nil
        scrollView.removeFromSuperview()
        viewportScrollView = nil
        viewportCanvasView = nil
        viewportBorderView = nil
    }

    private func refreshViewportAppearance() {
        viewportScrollView?.backgroundColor = Theme.sidebar
        viewportBorderView?.layer?.borderColor = Theme.divider.cgColor
        viewportBorderView?.layer?.backgroundColor = Theme.background.cgColor
    }
}

/// Flipped scrollable canvas backing a fixed-size WKWebView frame.
private final class BrowserViewportCanvasView: NSView {
    var onBackgroundClicked: (() -> Void)?

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onBackgroundClicked?()
        super.mouseDown(with: event)
    }
}
