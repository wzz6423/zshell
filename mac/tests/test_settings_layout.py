"""Exercise real AppKit settings cards across language and width changes."""

import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest
import uuid


REPO = Path(__file__).resolve().parents[2]

HARNESS = r'''
import AppKit
import QuartzCore
import Combine

// The pane only needs its settings publisher; no app services run in this probe.
final class AppSettings: ObservableObject { static let shared = AppSettings() }
final class Updater {
    static let shared = Updater()
    @Published var automaticallyChecksForUpdates = false
    @Published var allowsAutomaticUpdates = false
    @Published var automaticallyDownloadsUpdates = false
}
struct SettingsSearchResult: Equatable {
    let category: SettingsCategory
    let title: String
    let section: String?
    var rowIdentifier: String? = nil
}
enum SettingsSearchIndex {
    static func results(for query: String) -> [SettingsSearchResult] {
        (0..<40).map { SettingsSearchResult(category: .editor, title: "Font \($0)", section: "Text") }
    }
}

// Only tool scanning/installing is replaced; the recommendation pane and row creation are production code.
struct RecommendedToolState {
    enum Location { case homebrew, external }
    var hasCheckedInstallation = false
    var installedVersion: String?
    var location: Location?
    var latestVersion: String?
    var error: String?
    var isInstalled: Bool { location != nil }
    var hasUpdate: Bool { installedVersion != nil && latestVersion != nil && installedVersion != latestVersion }
}
final class RecommendedToolService: ObservableObject {
    static weak var fixture: RecommendedToolService?
    @Published var states: [RecommendedTool: RecommendedToolState] = [:]
    var isRefreshing = false
    var isBusy = false
    var activeTool: RecommendedTool?
    var homebrewURL: URL?
    var error: String?
    var missingTools: [RecommendedTool] { [] }
    var updatableTools: [RecommendedTool] { [] }
    init() { Self.fixture = self }
    func refresh(force: Bool = false) async {}
    func install(_ tools: [RecommendedTool]) async {}
}
struct SettingsVisibility {
    static let recommendationsDidChange = PassthroughSubject<Void, Never>()
    struct Recommendations {
        var homebrewAvailable: Bool
        var hasMissingTools: Bool
        var hasUpdatableTools: Bool
        var installMissing: Bool { homebrewAvailable && hasMissingTools }
        var updateAll: Bool { homebrewAvailable && hasUpdatableTools }
    }
    static func updateRecommendations(_ recommendations: Recommendations) {}
}

final class ProbePane: SettingsPaneViewController {
    let reset = SettingsButtonRow(title: String(localized: "Reset to Defaults")) {}
    let previous = SettingsActionButton(title: String(localized: "Previous")) {}
    let next = SettingsActionButton(title: String(localized: "Next")) {}
    lazy var pagination = SettingsStackRow(centered: [previous, NSTextField(labelWithString: "2 / 4"), next])
    let actions = SettingsButtonFlowRow(views: ["Manage Extensions", "Import Browser Data", "Browser Data Access", "History"].map {
        SettingsActionButton(title: $0) {}
    })
    let support = AgentCLISupportSettingsView(frame: .zero)
    lazy var card = SettingsGroup(rows: [SettingsCustomRow(support)])
    let cellWidth = SettingsSliderRow(
        title: String(localized: "Cell width"), range: 0.75...2, format: .percent,
        step: 0.05, showsStepper: true, symbolName: "arrow.left.and.right",
        symbolColor: SettingsCategory.appearance.iconColor, onChange: { _ in }
    )
    let cursorShape = TerminalCursorShapeSettingsView(frame: .zero)
    let cursorBlinking = TerminalCursorBlinkingSettingsView(frame: .zero)
    let wrappedTitle = SettingsRow(
        title: String(localized: "Double-click empty space to create a session"),
        description: "",
        control: SettingsSwitch { _ in }
    )
    let editorRow = SettingsRow(title: String(localized: "External editor"), control: SettingsSwitch { _ in })
    let presence = SettingsRow(
        title: String(localized: "Show Zshell in"),
        description: String(localized: "With a menu bar icon, closing the last workspace window keeps its terminals running."),
        control: SettingsPopUpButton<Int>(items: [.value(String(localized: "Dock Only"), 0)], onChange: { _ in }),
        symbolName: "menubar.rectangle"
    )
    let gitProxy = SettingsRow(
        title: String(localized: "Use proxy for Git"),
        description: String(localized: "Applies to Git panel actions, pull request status, and Git in terminals opened afterwards."),
        control: SettingsSwitch { _ in }, symbolName: "network"
    )
    lazy var proxyAddress: SettingsRow = {
        let field = NSTextField(string: "http://127.0.0.1:7897")
        field.controlSize = .small
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        return SettingsRow(
            title: String(localized: "Proxy address"),
            description: String(localized: "HTTP, HTTPS, or SOCKS proxy URL. Changes apply to terminals opened afterwards."),
            control: field, symbolName: "link"
        )
    }()
    let backend = SettingsBackendPicker { _ in }
    lazy var backendRow = SettingsRow(
        title: String(localized: "Backend"),
        description: String(localized: "Changes apply only to new terminals. Open shells keep their current backend."),
        control: backend
    )
    let ordinarySlider = SettingsSliderRow(
        title: String(localized: "Line height"), range: 0.75...2, format: .percent,
        step: 0.05, showsStepper: true, description: "", onChange: { _ in }
    )
    var contrastChanges: [Double] = []
    lazy var contrast = SettingsSliderRow(
        title: String(localized: "Minimum contrast"), range: 1...21, format: .ratio,
        step: 0.1, showsStepper: true, symbolName: "circle.lefthalf.filled",
        symbolColor: SettingsCategory.appearance.iconColor,
        description: String(localized: "Set to 1 to keep original terminal colors."),
        onChange: { [weak self] in self?.contrastChanges.append($0) }
    )
    override func makeGroups() -> [NSView] {
        [card, SettingsGroup(rows: [cellWidth, contrast, ordinarySlider]),
         SettingsGroup(rows: [wrappedTitle, editorRow, SettingsCustomRow(cursorShape), SettingsCustomRow(cursorBlinking), backendRow]),
         SettingsGroup(rows: [presence, gitProxy, proxyAddress, actions, pagination]), reset]
    }
}

final class ChoiceWindow: NSWindow {
    var pointer = NSPoint(x: -10, y: -10)
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { true }
}

@main struct LayoutProbe {
    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor static func iconIsCentered(in row: NSView, size: CGFloat = 32) -> Bool {
        guard let icon = descendants(row).compactMap({ $0 as? SettingsIconView }).first,
              let title = descendants(row).compactMap({ $0 as? NSTextField }).first(where: {
                  $0.font?.pointSize == NSFont.systemFontSize
              }) else { return false }
        let bounds = row.convert(icon.bounds, from: icon)
        var text = row.convert(title.bounds, from: title)
        if let stack = title.superview as? NSStackView, stack.orientation == .vertical {
            text = row.convert(stack.bounds, from: stack)
        } else if row is SettingsSliderRow, let detail = row.subviews.first(where: { $0 is NSTextField }) {
            text = text.union(detail.frame)
        }
        return abs(bounds.width - size) < 0.5
            && abs(bounds.width - bounds.height) < 0.5
            && abs(bounds.midY - text.midY) <= 1
            && bounds.maxX < text.minX && bounds.minX >= 0
    }

    @MainActor static func iconRendersGlyph(in row: NSView) -> Bool {
        guard let icon = descendants(row).compactMap({ $0 as? SettingsIconView }).first else { return false }
        let bitmap = icon.bitmapImageRepForCachingDisplay(in: icon.bounds)!
        icon.cacheDisplay(in: icon.bounds, to: bitmap)
        return (0..<bitmap.pixelsHigh).contains { y in
            (0..<bitmap.pixelsWide).contains { x in
                let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                return min(color.redComponent, color.greenComponent, color.blueComponent) > 0.85
            }
        }
    }

    @MainActor static func glyphGeometry(named name: String, size: CGFloat, appearance: NSAppearance.Name) -> [String: Any] {
        let icon = SettingsIconView(symbolName: name, color: .systemIndigo, size: size)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let content = NSView()
        window.contentView = content
        content.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
        ])
        content.layoutSubtreeIfNeeded()
        let bitmap = icon.bitmapImageRepForCachingDisplay(in: icon.bounds)!
        icon.cacheDisplay(in: icon.bounds, to: bitmap)
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                if min(color.redComponent, color.greenComponent, color.blueComponent) > 0.85 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        precondition(maxX >= minX && maxY >= minY)
        let scaleX = icon.bounds.width / CGFloat(bitmap.pixelsWide)
        let scaleY = icon.bounds.height / CGFloat(bitmap.pixelsHigh)
        let reference = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))!
        let referenceBitmap = NSBitmapImageRep(cgImage: reference.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
        var referenceMinX = referenceBitmap.pixelsWide, referenceMinY = referenceBitmap.pixelsHigh
        var referenceMaxX = -1, referenceMaxY = -1
        for y in 0..<referenceBitmap.pixelsHigh {
            for x in 0..<referenceBitmap.pixelsWide where (referenceBitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.85 {
                referenceMinX = min(referenceMinX, x); referenceMaxX = max(referenceMaxX, x)
                referenceMinY = min(referenceMinY, y); referenceMaxY = max(referenceMaxY, y)
            }
        }
        var cutoutSamples = 0, cutoutMismatches = 0
        if name == "star.circle.fill" || name == "arrow.down.circle.fill" {
            for y in 0..<15 {
                for x in 0..<15 {
                    let fractionX = 0.1 + (Double(x) + 0.5) / 15 * 0.8
                    let fractionY = 0.1 + (Double(y) + 0.5) / 15 * 0.8
                    let referenceX = referenceMinX + Int(fractionX * Double(referenceMaxX - referenceMinX + 1))
                    let referenceY = referenceMinY + Int(fractionY * Double(referenceMaxY - referenceMinY + 1))
                    let alpha = referenceBitmap.colorAt(x: referenceX, y: referenceY)!.alphaComponent
                    guard alpha < 0.15 || alpha > 0.85 else { continue }
                    let actualX = minX + Int(fractionX * Double(maxX - minX + 1))
                    let actualY = minY + Int(fractionY * Double(maxY - minY + 1))
                    let color = bitmap.colorAt(x: actualX, y: actualY)!.usingColorSpace(.deviceRGB)!
                    let isWhite = min(color.redComponent, color.greenComponent, color.blueComponent) > 0.85
                    cutoutSamples += 1
                    if isWhite != (alpha > 0.85) { cutoutMismatches += 1 }
                }
            }
        }
        window.close()
        return [
            "symbol": name,
            "tileSize": size,
            "appearance": appearance.rawValue,
            "pixelSize": max(scaleX, scaleY),
            "cutoutSamples": cutoutSamples,
            "cutoutMismatchFraction": Double(cutoutMismatches) / Double(max(cutoutSamples, 1)),
            "centerXOffset": CGFloat(minX + maxX + 1) / 2 * scaleX - icon.bounds.midX,
            "centerYOffset": CGFloat(minY + maxY + 1) / 2 * scaleY - icon.bounds.midY,
            "visibleWidth": CGFloat(maxX - minX + 1) * scaleX,
            "visibleHeight": CGFloat(maxY - minY + 1) * scaleY,
            "referenceWidth": CGFloat(referenceMaxX - referenceMinX + 1) * reference.size.width / CGFloat(referenceBitmap.pixelsWide),
            "referenceHeight": CGFloat(referenceMaxY - referenceMinY + 1) * reference.size.height / CGFloat(referenceBitmap.pixelsHigh),
        ]
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let searchBounds = NSRect(x: 0, y: 0, width: 200, height: 26)
        let search = NSSearchField(frame: searchBounds)
        search.cell = SettingsSearchFieldCell(textCell: "")
        let referenceSearch = NSSearchField(frame: searchBounds)
        for field in [search, referenceSearch] {
            field.isBezeled = true
            field.drawsBackground = false
            field.controlSize = .regular
            field.stringValue = "filter"
        }
        let searchCell = search.cell as! NSSearchFieldCell
        let referenceCell = referenceSearch.cell as! NSSearchFieldCell
        precondition(search.isEditable && search.isSelectable && searchCell.isScrollable,
                     "Glass search must remain editable and preserve selection and horizontal scrolling")
        precondition(searchCell.searchTextRect(forBounds: searchBounds) == referenceCell.searchTextRect(forBounds: searchBounds)
                     && searchCell.searchButtonRect(forBounds: searchBounds) == referenceCell.searchButtonRect(forBounds: searchBounds)
                     && searchCell.cancelButtonRect(forBounds: searchBounds) == referenceCell.cancelButtonRect(forBounds: searchBounds),
                     "Glass search fields must retain native spacing for the glyph, text, and clear button")
        var actionCount = 0
        let actionButton = SettingsActionButton(title: "Apply") { actionCount += 1 }
        let actionSize = actionButton.intrinsicContentSize
        actionButton.performClick(nil)
        actionButton.isEnabled = false
        actionButton.performClick(nil)
        precondition(actionCount == 1 && actionButton.intrinsicContentSize == actionSize,
                     "Glass actions must preserve native activation, disabled state, and sizing")
        var selectedValue = 0
        let popup = SettingsPopUpButton<Int>(items: [.value("First", 1), .separator, .value("Second", 2)]) {
            selectedValue = $0
        }
        popup.select(2)
        popup.sendAction(popup.action, to: popup.target)
        precondition(popup.indexOfSelectedItem == 2 && selectedValue == 2,
                     "Glass menus must preserve typed values across separators")
        if #available(macOS 26, *) {
            precondition(actionButton.bezelStyle == .glass && popup.bezelStyle == .glass,
                         "Settings actions and menus must use the native glass style")
            let row = SettingsRow(title: "Picker", control: popup)
            row.frame = NSRect(x: 0, y: 0, width: 420, height: 40)
            row.layoutSubtreeIfNeeded()
            let surface = descendants(row).compactMap { $0 as? SettingsPopUpSurface }.first!
            precondition(!popup.isBordered && descendants(surface).contains { $0 is NSGlassEffectView },
                         "Settings pickers must replace the flat native bezel with a glass surface")
            let point = NSPoint(x: surface.frame.minX + 1, y: surface.frame.midY)
            precondition(surface.hitTest(point) === popup,
                         "The full glass surface must activate the original native picker")
        }
        let choiceWindow = ChoiceWindow(contentRect: NSRect(x: -5000, y: -5000, width: 420, height: 120),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        choiceWindow.isReleasedWhenClosed = false
        let choices = (0..<3).map { index in
            SettingsCardButton(content: NSTextField(labelWithString: "Choice \(index)"),
                               insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
                               unselectedBorder: nil, accessibilityLabel: "Choice \(index)", action: {})
        }
        let picker = SettingsCardPicker(cards: choices, spacing: 14)
        picker.wantsLayer = true
        choiceWindow.contentView = picker
        picker.selectCard(choices[0])
        choiceWindow.orderFront(nil)
        picker.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let glass = picker.subviews.first as! SettingsGlassBackground
        let selectionLayer = glass.layer!
        func selectedFrame(_ choice: SettingsCardButton) -> NSRect {
            picker.convert(choice.bounds, from: choice).insetBy(dx: 1, dy: 1)
        }
        precondition(!glass.isHidden && glass.frame == selectedFrame(choices[0])
                     && glass.hitTest(NSPoint(x: glass.frame.midX, y: glass.frame.midY)) == nil,
                     "One non-interactive glass surface must sit behind the previews")
        precondition(choices[0].accessibilityValue() as? Bool == true
                     && selectionLayer.animation(forKey: SelectionMotion.key) == nil,
                     "Initial selection must be immediate and accessible")
        let choiceFrames = choices.map(\.frame)
        let choiceContent = choices[0].subviews.last!
        let contentFrame = choiceContent.frame
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        choiceWindow.pointer = choices[0].convert(NSPoint(x: choices[0].bounds.midX, y: choices[0].bounds.midY), to: nil)
        choices.forEach { $0.updateTrackingAreas(); $0.displayIfNeeded() }
        precondition(choices.map(\.isHovered) == [true, false, false]
                     && abs(choiceContent.layer!.transform.m11 - (reduceMotion ? 1 : 1.015)) < 0.0001,
                     "Only the preview underneath the pointer should react to hover")
        choiceWindow.pointer = NSPoint(x: picker.bounds.midX, y: 5)
        choices.forEach { $0.updateTrackingAreas(); $0.displayIfNeeded() }
        precondition(!choices.contains(where: { $0.isHovered }) && choiceContent.layer!.transform.m11 == 1,
                     "Moving off the row must restore all previews")
        let center = NSPoint(x: choices[0].frame.midX, y: choices[0].frame.midY)
        precondition(choices[0].hitTest(center) === choices[0],
                     "Preview content must activate the enclosing choice")
        choices[0].highlight(true)
        precondition(abs(choiceContent.layer!.transform.m11 - (reduceMotion ? 1 : 0.97)) < 0.0001,
                     "Press feedback must follow the native button tracking state")
        precondition(choiceContent.frame == contentFrame && choices.map(\.frame) == choiceFrames,
                     "Press feedback must preserve layout and hit targets")
        choices[0].highlight(false)
        precondition(choiceContent.layer!.transform.m11 == 1)
        picker.selectCard(choices[1])
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        let visibleFrame = selectionLayer.presentation()?.frame ?? glass.frame
        if !reduceMotion {
            precondition(visibleFrame.midX > selectedFrame(choices[0]).midX
                         && visibleFrame.midX < selectedFrame(choices[1]).midX,
                         "The glass must cross the space between choices")
        }
        picker.selectCard(choices[0])
        if !reduceMotion {
            let animation = selectionLayer.animation(forKey: SelectionMotion.key) as! CAAnimationGroup
            let position = animation.animations!.first { ($0 as? CAPropertyAnimation)?.keyPath == "position" } as! CASpringAnimation
            let expected = NSPoint(x: visibleFrame.minX + visibleFrame.width * selectionLayer.anchorPoint.x,
                                   y: visibleFrame.minY + visibleFrame.height * selectionLayer.anchorPoint.y)
            let actual = (position.fromValue as! NSValue).pointValue
            precondition(hypot(actual.x - expected.x, actual.y - expected.y) < 0.5,
                         "Rapid choice reversal must continue from the visible selection")
        }
        picker.selectCard(choices[2])
        RunLoop.main.run(until: Date().addingTimeInterval(0.75))
        precondition(choices.map(\.isSelectedCard) == [false, false, true]
                     && choices.map(\.frame) == choiceFrames,
                     "Rapid changes must leave the latest choice selected without layout drift")
        precondition(glass.frame == selectedFrame(choices[2])
                     && choices[0].accessibilityValue() as? Bool == false
                     && choices[2].accessibilityValue() as? Bool == true
                     && selectionLayer.animation(forKey: SelectionMotion.key) == nil,
                     "The glass and accessibility state must settle on the latest choice")
        choiceWindow.setContentSize(NSSize(width: 380, height: 120))
        picker.layoutSubtreeIfNeeded()
        precondition(glass.frame == selectedFrame(choices[2]) && choices.map(\.frame) != choiceFrames,
                     "Resizing must keep the selection behind the same card")
        choices[2].isEnabled = false
        precondition(choices[2].hitTest(NSPoint(x: choices[2].frame.midX, y: choices[2].frame.midY)) == nil,
                     "Disabled choices must not intercept input")
        picker.selectCard(nil)
        precondition(glass.isHidden && !choices.contains(where: { $0.isSelectedCard }))
        choiceWindow.close()
        let controller = SettingsSidebarViewController()
        let focusWindow = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 250, height: 520),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        focusWindow.isReleasedWhenClosed = false
        focusWindow.contentViewController = controller
        focusWindow.setContentSize(NSSize(width: 250, height: 520))
        focusWindow.orderFront(nil)
        controller.onSelect = { [weak controller] in controller?.select($0, animated: true) }
        controller.onSelectResult = { [weak controller] in controller?.select($0, animated: true) }
        controller.select(.general, animated: false)
        focusWindow.displayIfNeeded()
        let categoryRows = descendants(controller.view).compactMap { $0 as? SettingsSidebarRow }
        let focusScroll = descendants(controller.view).compactMap { $0 as? SettingsScrollView }.first!
        func radius(_ view: NSView) -> Double {
            ((view.layer?.filters?.first as? CIFilter)?.value(forKey: kCIInputRadiusKey) as? NSNumber)?.doubleValue ?? 0
        }
        let selected = categoryRows[1]
        selected.sendAction(selected.action, to: selected.target)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        precondition(selected.isSelectedRow && radius(selected) == 0, "Selected sidebar row must remain sharp")
        if !reduceMotion {
            precondition(radius(categoryRows[0]) > 0 && radius(categoryRows[4]) > radius(categoryRows[0]),
                         "Other sidebar rows must stay progressively blurred until scrolling")
            precondition(descendants(controller.view).contains { $0 is NSTextField && radius($0) > 0 },
                         "Section headers must recede with unselected rows")
        }
        for row in [categoryRows[3], selected, categoryRows[2]] {
            row.sendAction(row.action, to: row.target)
            precondition(row.isSelectedRow && radius(row) == 0, "Rapid reselection must clear the new target")
        }
        focusScroll.contentView.scroll(to: NSPoint(x: 0, y: 80))
        focusScroll.reflectScrolledClipView(focusScroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        precondition(descendants(controller.view).allSatisfy { radius($0) == 0 },
                     "Scrolling must restore clear rows and section headers")
        let edgeScales = categoryRows.map { $0.layer?.transform.m11 ?? 1 }
        if reduceMotion {
            precondition(edgeScales.allSatisfy { $0 == 1 })
        } else {
            precondition(edgeScales.contains { $0 < 1 } && edgeScales.contains { $0 > 1 },
                         "Sidebar items must shrink at the top and grow at the bottom after focus clears")
        }
        let searchField = descendants(controller.view).compactMap { $0 as? NSSearchField }.first!
        controller.focusSearch()
        precondition(searchField.focusRingType == .none && searchField.currentEditor() != nil
                     && focusWindow.firstResponder === searchField.currentEditor(),
                     "Settings search must accept keyboard focus without a blue ring")
        searchField.stringValue = "font"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        focusWindow.displayIfNeeded()
        let results = descendants(controller.view).compactMap { $0 as? SettingsSidebarRow }.filter { !$0.isHiddenOrHasHiddenAncestor }
        let visibleResults = results.filter { !$0.visibleRect.intersection($0.bounds).isEmpty }
        visibleResults[0].sendAction(visibleResults[0].action, to: visibleResults[0].target)
        precondition(radius(visibleResults[0]) == 0 && (reduceMotion || radius(visibleResults[1]) > 0)
                     && radius(results.last!) == 0, "Only visible unselected search results should blur")
        if !reduceMotion {
            focusWindow.setContentSize(NSSize(width: 250, height: 680))
            focusWindow.displayIfNeeded()
            let newlyVisible = results.filter { !visibleResults.contains($0) && !$0.bounds.intersection($0.visibleRect).isEmpty }
            precondition(!newlyVisible.isEmpty && newlyVisible.allSatisfy { radius($0) > 0 },
                         "Resizing must apply focus to newly visible search results")
        }
        controller.clearSearch()
        precondition(categoryRows.allSatisfy { radius($0) == 0 }, "Clearing search must not leave the categories blurred")
        focusWindow.close()
        var samples: [[String: Any]] = []
        var sidebarMotionStarted = false
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            let pane = ProbePane()
            let sidebar = SettingsSidebarRow(category: .editor)
            sidebar.translatesAutoresizingMaskIntoConstraints = false
            let sidebarWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                         styleMask: [.titled], backing: .buffered, defer: false)
            sidebarWindow.isReleasedWhenClosed = false
            let sidebarContent = NSView()
            sidebarWindow.contentView = sidebarContent
            sidebarContent.addSubview(sidebar)
            let result = SettingsSidebarRow(result: SettingsSearchResult(category: .editor, title: "Font", section: "Text"))
            result.translatesAutoresizingMaskIntoConstraints = false
            sidebarContent.addSubview(result)
            NSLayoutConstraint.activate([
                sidebar.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor),
                sidebar.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor),
                sidebar.topAnchor.constraint(equalTo: sidebarContent.topAnchor),
                result.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
                result.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
                result.topAnchor.constraint(equalTo: sidebar.bottomAnchor),
            ])
            sidebarContent.layoutSubtreeIfNeeded()
            for row in [sidebar, result] {
                for child in descendants(row) where child is NSTextField || child is SettingsIconView {
                    let point = child.convert(NSPoint(x: child.bounds.midX, y: child.bounds.midY), to: sidebarContent)
                    precondition(sidebarContent.hitTest(point) === row,
                                 "Clicking a sidebar title, subtitle or icon must hit the row button")
                    precondition((child as? NSTextField)?.isSelectable != true,
                                 "Sidebar labels must not start a text selection")
                }
            }
            let sidebarIcon = descendants(sidebar).compactMap { $0 as? SettingsIconView }.first!
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if !reduceMotion {
                let event = NSEvent.enterExitEvent(
                    with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: sidebarWindow.windowNumber, context: nil, eventNumber: 1,
                    trackingNumber: 1, userData: nil)!
                sidebar.mouseEntered(with: event)
            }
            sidebarMotionStarted = sidebarIcon.layer?.sublayers?.contains { overlay in
                overlay.sublayers?.contains { $0.animation(forKey: "zshell.settings.icon.glyph") != nil } ?? false
            } ?? false
            let recommendations = SettingsRecommendationsPane()
            let recommendationWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                                                styleMask: [.titled], backing: .buffered, defer: false)
            recommendationWindow.isReleasedWhenClosed = false
            recommendationWindow.contentViewController = recommendations
            let downloadButton = descendants(recommendations.view).compactMap { $0 as? SettingsActionButton }.first {
                $0.accessibilityLabel() == String(localized: "Manage \(RecommendedTool.quietMD.name)")
            }!
            let toolActions = downloadButton.superview as! NSStackView
            var ancestor: NSView? = toolActions
            while !(ancestor is SettingsRow) { ancestor = ancestor?.superview }
            let toolRow = ancestor as! SettingsRow
            let toolService = RecommendedToolService.fixture!
            pane.setCategory(.automation)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 660, height: 460),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = pane
            let toggle = pane.support.subviews.compactMap { $0 as? NSSwitch }.first!
            let text = pane.support.subviews.compactMap { $0 as? NSStackView }.first!
            for width in [760.0, 470, 900, 470, 760] {
                window.setContentSize(NSSize(width: width, height: 460))
                recommendationWindow.setContentSize(NSSize(width: width, height: 640))
                for hasError in [false, true, false] {
                    pane.backend.select(hasError ? .alacritty : .libghostty)
                    pane.cellWidth.setValue(hasError ? 2 : 0.75)
                    pane.contrast.setValue(hasError ? 21 : 1)
                    pane.wrappedTitle.setDescription(hasError
                        ? String(localized: "Copy Finder files and folders into local projects. File → Import Files… is always available.") : "")
                    toolService.states[.quietMD] = RecommendedToolState(
                        hasCheckedInstallation: true, installedVersion: "1", location: .external,
                        latestVersion: hasError ? "2" : "1"
                    )
                    pane.support.changeHandler = { _ in
                        if hasError {
                            throw NSError(domain: "LayoutProbe", code: 1, userInfo: [
                                NSLocalizedDescriptionKey:
                                    "The integration could not be enabled. Check the configuration directory permissions and try again."
                            ])
                        }
                    }
                    toggle.performClick(nil)
                    for _ in 0..<3 {
                        pane.view.layoutSubtreeIfNeeded()
                        recommendations.view.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                    }
                    sidebar.isSelectedRow = hasError
                    sidebarContent.layoutSubtreeIfNeeded()
                    let button = pane.reset.button
                    let start = pane.previous.convert(pane.previous.bounds, to: pane.pagination)
                    let end = pane.next.convert(pane.next.bounds, to: pane.pagination)
                    precondition(abs(start.union(end).midX - pane.pagination.bounds.midX) < 1,
                                 "The complete pagination control must be centered")
                    precondition(abs(button.alignmentRect(forFrame: button.frame).maxX - pane.reset.bounds.maxX) < 1,
                                 "A standalone action must align to the trailing edge")
                    let lines = Dictionary(grouping: pane.actions.subviews, by: { $0.frame.minY })
                    precondition(lines.keys.min() == 0,
                                 "Browser actions must start at the top of their row")
                    for line in lines.values {
                        precondition(abs(line.first!.frame.minX) < 1
                                     && line.last!.frame.maxX <= pane.actions.bounds.maxX + 1
                                     && zip(line, line.dropFirst()).allSatisfy { $0.frame.maxX < $1.frame.minX },
                                     "Wrapped browser actions must stay leading-aligned in their original order")
                    }
                    let backendHeaders = descendants(pane.backend).compactMap { $0 as? NSStackView }.filter {
                        $0.orientation == .horizontal && $0.arrangedSubviews.first is NSImageView
                            && $0.arrangedSubviews.last is NSTextField
                    }
                    let selectedBackend = descendants(pane.backend).compactMap { $0 as? SettingsCardButton }
                        .first { $0.isSelectedCard }!
                    let backdrop = pane.backend.selectionBackground
                    let glow = backdrop.layer!.sublayers!.compactMap { $0 as? CAGradientLayer }.first!
                    let tint = NSColor(cgColor: (glow.colors as! [CGColor])[0])!.usingColorSpace(.sRGB)!
                    precondition(glow.frame == backdrop.bounds && glow.cornerRadius > 0 && tint.blueComponent > tint.redComponent
                        && backdrop.frame == pane.backend.convert(selectedBackend.bounds, from: selectedBackend).insetBy(dx: 1, dy: 1),
                        "The blue glow must stay on the selected backend as the picker resizes")
                    let labels = text.arrangedSubviews.compactMap { $0 as? NSTextField }
                        .filter { !$0.isHidden }
                    let wrappedLabels = descendants(pane.wrappedTitle).compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
                    let sliderStack = pane.cellWidth.subviews.first as! NSStackView
                    let slider = sliderStack.arrangedSubviews.compactMap { $0 as? NSSlider }.first!
                    let contrastStack = pane.contrast.subviews.first as! NSStackView
                    let contrastSlider = contrastStack.arrangedSubviews.compactMap { $0 as? NSSlider }.first!
                    let contrastStepper = contrastStack.arrangedSubviews.compactMap { $0 as? NSStepper }.first!
                    let contrastDescription = pane.contrast.subviews.compactMap { $0 as? NSTextField }.first!
                    let expectedRatio = hasError ? 21.0 : 1.0
                    precondition(downloadButton.title == (hasError ? String(localized: "Download Update") : String(localized: "Download")))
                    let actionsRect = toolRow.convert(toolActions.bounds, from: toolActions)
                    let downloadRect = toolRow.convert(
                        downloadButton.alignmentRect(forFrame: downloadButton.frame), from: toolActions
                    )
                    let backendStack = pane.backendRow.subviews.first as! NSStackView
                    let backendRect = pane.backendRow.convert(pane.backend.bounds, from: pane.backend)
                    let backendLabels = backendStack.arrangedSubviews.first!
                    let backendLabelRect = pane.backendRow.convert(backendLabels.bounds, from: backendLabels)
                    precondition(contrastSlider.doubleValue == expectedRatio && contrastStepper.doubleValue == expectedRatio)
                    precondition(contrastSlider.accessibilityLabel() == String(localized: "Minimum contrast"))
                    samples.append([
                        "language": language.rawValue, "width": width, "hasError": hasError,
                        "cardHeight": pane.card.frame.height,
                        "rowHeight": pane.support.frame.height,
                        "fittingTextHeight": text.fittingSize.height,
                        "labelCount": labels.count,
                        "toolActionsTrailingGap": toolRow.bounds.maxX - actionsRect.maxX,
                        "downloadTrailingGap": toolRow.bounds.maxX - downloadRect.maxX,
                        "toolButtonsFit": toolActions.arrangedSubviews.allSatisfy {
                            abs($0.frame.width - $0.fittingSize.width) <= 2 && $0.frame.minX >= 0
                                && $0.frame.maxX <= toolActions.bounds.maxX + 2
                        },
                        "cellWidthIconSquare": iconIsCentered(in: pane.cellWidth),
                        "cellWidthSliderFits": slider.frame.width > 40 && slider.frame.maxX <= pane.cellWidth.bounds.maxX,
                        "cellWidthLabelsFit": descendants(sliderStack).compactMap { $0 as? NSTextField }.allSatisfy {
                            $0.frame.height + 1 >= $0.cell!.cellSize(forBounds: NSRect(
                                x: 0, y: 0, width: $0.frame.width, height: 10000
                            )).height
                        },
                        "contrastIconSquare": iconIsCentered(in: pane.contrast),
                        "wrappedTitleAligned": iconIsCentered(in: pane.wrappedTitle),
                        "sharedIconsCentered": [pane.presence, pane.gitProxy, pane.proxyAddress, pane.backendRow, toolRow]
                            .allSatisfy { iconIsCentered(in: $0) },
                        "sharedTitlesCentered": [pane.editorRow, pane.ordinarySlider].allSatisfy { iconIsCentered(in: $0) },
                        "generalLabelsFit": [pane.presence, pane.gitProxy, pane.proxyAddress].allSatisfy { row in
                            let stack = row.subviews.first as! NSStackView
                            return descendants(stack.arrangedSubviews.first!).compactMap { $0 as? NSTextField }.allSatisfy {
                                $0.frame.height + 1 >= $0.cell!.cellSize(forBounds: NSRect(
                                    x: 0, y: 0, width: $0.frame.width, height: 10000
                                )).height
                            }
                        },
                        "generalControlsCentered": [pane.presence, pane.gitProxy, pane.proxyAddress].allSatisfy { row in
                            let stack = row.subviews.first as! NSStackView
                            let control = stack.arrangedSubviews.last!
                            let rect = row.convert(control.alignmentRect(forFrame: control.frame), from: stack)
                            return abs(rect.midY - row.bounds.midY) <= 1
                                && rect.minX >= 0 && rect.maxX <= row.bounds.maxX + 1
                        },
                        "compoundLayoutFits": backendRect.minX >= 0 && backendRect.maxX <= pane.backendRow.bounds.maxX + 1
                            && (backendStack.orientation == .vertical
                                ? backendRect.maxY <= backendLabelRect.minY
                                    && abs(backendRect.width - pane.backendRow.bounds.width) <= 1
                                : backendRect.minX >= backendLabelRect.maxX),
                        "supportIconCentered": iconIsCentered(in: pane.support),
                        "customIconsMatchTitles": [pane.cursorShape, pane.cursorBlinking]
                            .allSatisfy { iconIsCentered(in: $0) },
                        "externalEditorIconVisible": iconRendersGlyph(in: pane.editorRow),
                        "sidebarIconMatchesTitle": [sidebar, result].allSatisfy { iconIsCentered(in: $0, size: 24) },
                        "backendIconsMatchTitles": backendHeaders.filter { $0.arrangedSubviews.count == 2
                            && ($0.arrangedSubviews.last as? NSTextField)?.font?.pointSize == NSFont.systemFontSize
                        }.count == TerminalBackend.selectable.count && backendHeaders.filter {
                            ($0.arrangedSubviews.last as? NSTextField)?.font?.pointSize == NSFont.systemFontSize
                        }.allSatisfy { header in
                            let icon = header.arrangedSubviews.first!, name = header.arrangedSubviews.last as! NSTextField
                            return abs(icon.frame.height - 32) < 0.5
                                && abs(icon.frame.width - icon.frame.height) < 0.5
                                && icon.frame.maxX <= name.frame.minX
                        },
                        "wrappedTitleFits": wrappedLabels.count == (hasError ? 2 : 1) && wrappedLabels.allSatisfy {
                            $0.frame.height + 1 >= $0.cell!.cellSize(forBounds: NSRect(
                                x: 0, y: 0, width: $0.frame.width, height: 10000
                            )).height
                        },
                        "contrastSliderFits": contrastSlider.frame.width > 40 && contrastStepper.frame.maxX <= pane.contrast.bounds.maxX,
                        "contrastLabelsFit": (descendants(contrastStack).compactMap { $0 as? NSTextField } + [contrastDescription]).allSatisfy {
                            $0.frame.height + 1 >= $0.cell!.cellSize(forBounds: NSRect(
                                x: 0, y: 0, width: $0.frame.width, height: 10000
                            )).height
                        },
                        "labelsFit": labels.allSatisfy {
                            $0.frame.height + 1 >= $0.cell!.cellSize(forBounds: NSRect(
                                x: 0, y: 0, width: $0.frame.width, height: 10000
                            )).height
                        },
                    ])
                    contrastStepper.doubleValue = 7.1
                    contrastStepper.sendAction(contrastStepper.action, to: contrastStepper.target)
                    precondition(pane.contrastChanges.last == 7.1 && contrastSlider.doubleValue == 7.1)
                    contrastSlider.doubleValue = 3.04
                    contrastSlider.sendAction(contrastSlider.action, to: contrastSlider.target)
                    precondition(pane.contrastChanges.last == 3 && contrastStepper.doubleValue == 3)
                }
            }
            window.close()
            sidebarWindow.close()
            recommendationWindow.close()
        }
        let glyphs = [NSAppearance.Name.aqua, .darkAqua].flatMap { appearance in
            [24.0, 32.0].flatMap { size in
                Array(Set(SettingsCategory.allCases.map(\.symbolName) + mappedRowSymbols)).sorted()
                    .map { glyphGeometry(named: $0, size: size, appearance: appearance) }
            }
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: [
            "samples": samples,
            "glyphs": glyphs,
            "reduceMotion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            "sidebarMotionStarted": sidebarMotionStarted,
        ]))
    }
}
'''


class SettingsLayoutTests(unittest.TestCase):
    def test_card_fits_wrapped_text_after_resize_and_error_changes(self):
        with tempfile.TemporaryDirectory(prefix="zshell-settings-layout-") as temporary:
            root = Path(temporary)
            contents = root / "LayoutProbe.app/Contents"
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            binary = contents / "MacOS/LayoutProbe"
            binary.parent.mkdir()
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "sh.zshell.settings-layout-test." + uuid.uuid4().hex,
                "CFBundleExecutable": binary.name,
                "CFBundleDevelopmentRegion": "en",
                "CFBundlePackageType": "APPL",
            }))
            source = REPO / "mac/zshell"
            subprocess.run([
                "xcrun", "xcstringstool", "compile", str(source / "Localizable.xcstrings"),
                "--output-directory", str(resources),
            ], check=True, capture_output=True, text=True)
            harness = root / "Harness.swift"
            category = (source / "Settings/SettingsWindowController.swift").read_text()
            category = category[category.index("enum SettingsCategory:"):category.index("    func makePane()")]
            cursor = (source / "TerminalCursorSettings.swift").read_text()
            cursor = cursor[cursor.index("enum TerminalCursorShape:"):cursor.index("    var ghosttyValue:")] + "}\n"
            backend = (source / "TerminalBackend.swift").read_text()
            backend = backend[backend.index("enum TerminalBackend:"):backend.index("    /// Builds this backend's surface")] + "}\n"
            backend += "struct TerminalBackendHighlight { let title: String; let isPositive: Bool }\n"
            sidebar = (source / "Settings/SettingsSidebar.swift").read_text()
            pane_kit = (source / "Settings/SettingsPaneKit.swift").read_text()
            symbols = re.findall(r'Icon\(name:\s*"([^"]+)"', pane_kit)
            symbols.extend(re.findall(r'\],\s*"([^"]+)"\s*,\s*\.', pane_kit))
            symbols.extend(re.findall(r'^\s*"([^"]+)",\s*\.[a-z]+\),', pane_kit, re.M))
            for path in list((source / "Settings").glob("*.swift")) + [
                source / "TerminalCursorSettingsView.swift", source / "AgentCLISupportSettingsView.swift",
            ]:
                symbols.extend(re.findall(r'symbolName:\s*"([^"]+)"', path.read_text()))
            mapped_symbols = "let mappedRowSymbols = " + json.dumps(list(dict.fromkeys(symbols))) + "\n"
            harness.write_text(HARNESS.replace("import Combine\n", "import Combine\n" + category + "}\n" + cursor + backend + sidebar + mapped_symbols, 1))
            subprocess.run([
                "swiftc", "-parse-as-library", "-module-cache-path", str(root / "modules"),
                str(source / "AppLocalization.swift"),
                str(source / "AgentCLISupportSettingsView.swift"),
                str(source / "TerminalCursorSettingsView.swift"),
                str(source / "Settings/SettingsRows.swift"),
                str(source / "RecommendedTool.swift"),
                str(source / "Settings/SettingsRecommendationsPane.swift"),
                str(source / "Settings/SettingsBackendPicker.swift"),
                str(source / "Settings/SettingsDraggableGlassLens.swift"),
                str(source / "Settings/SettingsCardButton.swift"),
                str(source / "Settings/SettingsPaneKit.swift"),
                str(source / "Settings/SettingsPaneViewController.swift"),
                str(source / "SelectionMotion.swift"),
                str(source / "ScrollEdgeMotion.swift"),
                str(source / "Settings/SettingsNavigationMotion.swift"),
                str(harness), "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            result = json.loads(subprocess.check_output([str(binary)], text=True, timeout=90))
            samples = result["samples"]
            for glyph in result["glyphs"]:
                with self.subTest(symbol=glyph["symbol"], tile_size=glyph["tileSize"], appearance=glyph["appearance"]):
                    if glyph["symbol"] in ("star.circle.fill", "arrow.down.circle.fill"):
                        self.assertGreater(glyph["cutoutSamples"], 100, glyph)
                        self.assertLessEqual(glyph["cutoutMismatchFraction"], 0.05, glyph)
                    self.assertAlmostEqual(glyph["centerXOffset"], 0, delta=glyph["pixelSize"] / 2, msg=glyph)
                    self.assertAlmostEqual(glyph["centerYOffset"], 0, delta=glyph["pixelSize"] / 2, msg=glyph)
                    self.assertAlmostEqual(glyph["visibleWidth"], glyph["referenceWidth"], delta=1, msg=glyph)
                    self.assertAlmostEqual(glyph["visibleHeight"], glyph["referenceHeight"], delta=1, msg=glyph)
            self.assertEqual(len({sample["language"] for sample in samples}), 17)
            self.assertEqual(len(samples), 17 * 5 * 3)
            if not result["reduceMotion"]:
                self.assertTrue(result["sidebarMotionStarted"])
            for sample in samples:
                with self.subTest(language=sample["language"], width=sample["width"],
                                  has_error=sample["hasError"]):
                    self.assertEqual(sample["labelCount"], 3 if sample["hasError"] else 2)
                    self.assertAlmostEqual(sample["toolActionsTrailingGap"], 0, delta=2, msg=sample)
                    self.assertAlmostEqual(sample["downloadTrailingGap"], 0, delta=2, msg=sample)
                    self.assertTrue(sample["toolButtonsFit"], sample)
                    self.assertTrue(sample["labelsFit"], sample)
                    self.assertTrue(sample["cellWidthIconSquare"], sample)
                    self.assertTrue(sample["cellWidthSliderFits"], sample)
                    self.assertTrue(sample["cellWidthLabelsFit"], sample)
                    self.assertTrue(sample["contrastIconSquare"], sample)
                    self.assertTrue(sample["wrappedTitleAligned"], sample)
                    self.assertTrue(sample["sharedIconsCentered"], sample)
                    self.assertTrue(sample["sharedTitlesCentered"], sample)
                    self.assertTrue(sample["generalLabelsFit"], sample)
                    self.assertTrue(sample["generalControlsCentered"], sample)
                    self.assertTrue(sample["compoundLayoutFits"], sample)
                    self.assertTrue(sample["supportIconCentered"], sample)
                    self.assertTrue(sample["customIconsMatchTitles"], sample)
                    self.assertTrue(sample["externalEditorIconVisible"], sample)
                    self.assertTrue(sample["wrappedTitleFits"], sample)
                    self.assertTrue(sample["sidebarIconMatchesTitle"], sample)
                    self.assertTrue(sample["backendIconsMatchTitles"], sample)
                    self.assertTrue(sample["contrastSliderFits"], sample)
                    self.assertTrue(sample["contrastLabelsFit"], sample)
                    self.assertAlmostEqual(sample["rowHeight"], sample["fittingTextHeight"], delta=1)
                    self.assertLess(sample["cardHeight"], 180, sample)
                    self.assertGreater(sample["rowHeight"], 20, sample)


if __name__ == "__main__":
    unittest.main()
