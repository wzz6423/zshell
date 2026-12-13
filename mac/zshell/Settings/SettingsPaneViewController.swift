//
//  SettingsPaneViewController.swift
//  zshell
//

import AppKit
import Combine

/// One category of settings, scrolling inside the detail side of the settings
/// window.
///
/// Subclasses describe themselves as groups of rows in ``makeGroups()`` and
/// refresh their controls in ``syncFromSettings()``; the base class owns the
/// scroller and the `AppSettings` subscription, so every category stays in step
/// with a change made anywhere else — the command palette, a live config
/// reload, or another pane.
class SettingsPaneViewController: NSViewController {
    let settings = AppSettings.shared

    let categoryTitle = NSTextField(wrappingLabelWithString: "")
    private let groupStack = NSStackView()
    private var category: SettingsCategory?
    private var observations: Set<AnyCancellable> = []

    var headerAccessory: NSView? { nil }
    private lazy var categoryHeader: NSView = {
        guard let headerAccessory else { return categoryTitle }
        let stack = NSStackView(views: [categoryTitle, headerAccessory])
        stack.alignment = .centerY
        stack.spacing = SettingsMetrics.labelControlGap
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.wantsLayer = true
        categoryTitle.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerAccessory.setContentHuggingPriority(.required, for: .horizontal)
        headerAccessory.setContentCompressionResistancePriority(.required, for: .horizontal)
        return stack
    }()

    var transitionViews: [NSView] { [categoryHeader, groupStack] }
    var isTransitioningOut = false {
        didSet {
            (view as? SettingsScrollView)?.isTransitioningOut = isTransitioningOut
        }
    }

    func makeScrollView() -> SettingsScrollView {
        categoryTitle.font = .systemFont(ofSize: 23, weight: .semibold)
        categoryTitle.isSelectable = false
        categoryTitle.maximumNumberOfLines = 0
        categoryTitle.stringValue = category?.title ?? ""
        categoryTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        categoryTitle.translatesAutoresizingMaskIntoConstraints = false
        categoryTitle.wantsLayer = true

        let scroll = SettingsScrollView(frame: .zero)
        scroll.drawsBackground = false
        scroll.contentView.wantsLayer = true
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scaleItems = { [weak self] in self?.applyScrollMotion($0) }
        return scroll
    }

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        motion.apply(categoryHeader, as: .title)
        for view in groupStack.arrangedSubviews { motion.apply(view) }
    }

    override func loadView() {
        let scroll = makeScrollView()
        let content = SettingsPaneContentView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.wantsLayer = true
        content.addSubview(categoryHeader)

        groupStack.orientation = .vertical
        groupStack.alignment = .leading
        groupStack.spacing = SettingsMetrics.groupSpacing
        groupStack.detachesHiddenViews = true
        groupStack.wantsLayer = true
        groupStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(groupStack)

        scroll.documentView = content

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            categoryHeader.leadingAnchor.constraint(
                equalTo: content.leadingAnchor,
                constant: SettingsMetrics.paneInset
            ),
            categoryHeader.trailingAnchor.constraint(
                equalTo: content.trailingAnchor,
                constant: -SettingsMetrics.paneInset
            ),
            categoryHeader.topAnchor.constraint(
                equalTo: content.topAnchor,
                constant: SettingsMetrics.paneVerticalInset
            ),
            groupStack.leadingAnchor.constraint(
                equalTo: content.leadingAnchor,
                constant: SettingsMetrics.paneInset
            ),
            groupStack.trailingAnchor.constraint(
                equalTo: content.trailingAnchor,
                constant: -SettingsMetrics.paneInset
            ),
            groupStack.topAnchor.constraint(
                equalTo: categoryHeader.bottomAnchor,
                constant: SettingsMetrics.groupSpacing
            ),
            groupStack.bottomAnchor.constraint(
                equalTo: content.bottomAnchor,
                constant: -SettingsMetrics.paneVerticalInset
            ),
        ])

        view = scroll
    }

    func setCategory(_ category: SettingsCategory) {
        self.category = category
        if isViewLoaded {
            categoryTitle.stringValue = category.title
        }
    }

    @discardableResult
    func revealSearchResult(_ title: String, in section: String? = nil, identifier: String? = nil) -> Bool {
        guard let scroll = view as? NSScrollView, let document = scroll.documentView else { return false }
        view.superview?.layoutSubtreeIfNeeded()
        view.layoutSubtreeIfNeeded()

        let group = section.flatMap { section in
            groupStack.arrangedSubviews.compactMap { $0 as? SettingsGroup }
                .first { $0.headerTitle == section && !$0.isHidden }
        }
        let searchRoot: NSView = group ?? document
        var fallback: NSView?
        func matchingRow(in current: NSView) -> NSView? {
            guard !current.isHidden else { return nil }
            if let identifier {
                if current.identifier?.rawValue == identifier { return current }
                for child in current.subviews {
                    if let row = matchingRow(in: child) { return row }
                }
                return nil
            }
            let matchesLabel = (current as? NSTextField).map { !$0.isEditable && $0.stringValue == title } ?? false
            let matchesButton = (current as? NSButton)?.title == title
            if matchesLabel || matchesButton || current.accessibilityLabel() == title {
                var ancestor: NSView? = current
                while let candidate = ancestor, candidate !== document {
                    if candidate is SettingsRow || candidate is SettingsSliderRow
                        || candidate is SettingsCustomRow || candidate is SettingsButtonRow || candidate is SettingsStackRow
                    {
                        return candidate
                    }
                    ancestor = candidate.superview
                }
                if fallback == nil { fallback = current }
            }
            for child in current.subviews {
                if let row = matchingRow(in: child) { return row }
            }
            return nil
        }

        guard let target = matchingRow(in: searchRoot) ?? fallback ?? group else { return false }
        let targetRect = target.convert(target.bounds, to: document)
        let clip = scroll.contentView
        // Full-height content scrolls beneath the toolbar; keep the match below it.
        let minY = document.bounds.minY - scroll.contentInsets.top
        let maxY = max(minY, document.bounds.maxY - clip.bounds.height + scroll.contentInsets.bottom)
        let maxX = max(document.bounds.minX, document.bounds.maxX - clip.bounds.width)
        let origin = NSPoint(
            x: min(max(clip.bounds.minX, document.bounds.minX), maxX),
            y: min(max(targetRect.minY - scroll.contentInsets.top - 20, minY), maxY)
        )
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        return true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        for group in makeGroups() {
            groupStack.addArrangedSubview(group)
            group.widthAnchor.constraint(equalTo: groupStack.widthAnchor).isActive = true
        }
        syncFromSettings()
        // `@Published` fires from `willSet`, so the new value is only readable
        // one main-queue hop later.
        AppSettings.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromSettings() }
            .store(in: &observations)
    }

    /// The groups this pane shows, top to bottom. Called once, after the view
    /// loads.
    func makeGroups() -> [NSView] { [] }

    /// Pushes the stored settings into this pane's controls. Programmatic
    /// updates don't fire target/action, so this can't loop back.
    func syncFromSettings() {}

    /// Keeps a subscription alive for the pane's lifetime, for panes that watch
    /// something besides `AppSettings`.
    func observe(_ cancellable: AnyCancellable) {
        cancellable.store(in: &observations)
    }
}

extension SettingsGroup: ScrollEdgeMotion.Container {
    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        forEachScrollItem { motion.apply($0) }
    }
}

extension SettingsButtonRow: ScrollEdgeMotion.Container {
    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        motion.apply(button)
    }
}

/// The scrolled content. Flipped so the groups stack from the top down.
private final class SettingsPaneContentView: NSView {
    override var isFlipped: Bool { true }
}
