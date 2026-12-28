//
//  AppWindowPresentation.swift
//  zshell
//

import AppKit

/// Keeps ordinary AppKit windows attached to the Zshell window that opened
/// them. A missing host is treated as "do not present" rather than falling
/// back to the pointer screen or activating another application.
@MainActor
enum AppWindowPresentation {
    static let openingKey = "window.open"

    enum Placement {
        case centered
        case topCentered(CGFloat)
    }

    static func hostWindow(relativeTo preferred: NSWindow? = nil) -> NSWindow? {
        for candidate in [preferred, NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }) {
            if let host = applicationWindow(owning: candidate) {
                return host
            }
        }
        return nil
    }

    static func attach(
        _ child: NSWindow,
        to host: NSWindow,
        placement: Placement
    ) {
        animateOpening(child)
        // Clear `isFloatingPanel` before applying `host.level`: on NSPanel,
        // setting `isFloatingPanel = false` resets `level` back to `.normal`.
        if let panel = child as? NSPanel {
            panel.isFloatingPanel = false
        }
        if child.parent !== host {
            child.parent?.removeChildWindow(child)
            host.addChildWindow(child, ordered: .above)
        }

        child.level = host.level
        var behavior = child.collectionBehavior
        behavior.remove(.canJoinAllSpaces)
        behavior.remove(.canJoinAllApplications)
        behavior.remove(.fullScreenAuxiliary)
        behavior.remove(.moveToActiveSpace)
        child.collectionBehavior = behavior
        position(child, relativeTo: host, placement: placement)
    }

    /// Updates `host.level` while keeping attached non-sheet child panels at
    /// `host.level` and preserving higher-level transient child windows (such as
    /// menus, popovers, and tooltips) whose level AppKit otherwise overwrites
    /// when a parent window changes level.
    static func applyWindowLevel(_ level: NSWindow.Level, to host: NSWindow) {
        var preservedLevels: [(NSWindow, NSWindow.Level)] = []
        var scanVisited = Set<ObjectIdentifier>([ObjectIdentifier(host)])
        collectHigherLevelChildren(of: host, into: &preservedLevels, visited: &scanVisited)

        if host.level != level {
            host.level = level
        }
        syncChildWindowLevels(of: host)

        for (child, originalLevel) in preservedLevels where child.level != originalLevel {
            child.level = originalLevel
        }
    }

    /// Synchronizes attached non-sheet child windows with `host.level` so open
    /// palettes and panels stay above a floating workspace window and return to
    /// normal level when the host is unpinned.
    static func syncChildWindowLevels(of host: NSWindow) {
        var visited = Set<ObjectIdentifier>([ObjectIdentifier(host)])
        syncChildWindowLevels(of: host, targetLevel: host.level, visited: &visited)
    }

    private static func collectHigherLevelChildren(
        of parent: NSWindow,
        into preserved: inout [(NSWindow, NSWindow.Level)],
        visited: inout Set<ObjectIdentifier>
    ) {
        for child in parent.childWindows ?? [] {
            guard visited.insert(ObjectIdentifier(child)).inserted else { continue }
            guard child.sheetParent == nil else { continue }
            if child.level.rawValue > NSWindow.Level.floating.rawValue {
                preserved.append((child, child.level))
            }
            collectHigherLevelChildren(of: child, into: &preserved, visited: &visited)
        }
    }

    private static func syncChildWindowLevels(
        of parent: NSWindow,
        targetLevel: NSWindow.Level,
        visited: inout Set<ObjectIdentifier>
    ) {
        for child in parent.childWindows ?? [] {
            guard visited.insert(ObjectIdentifier(child)).inserted else { continue }
            guard child.sheetParent == nil else { continue }
            // Leave higher-level transient AppKit windows (menus, tooltips, popovers) alone.
            guard child.level.rawValue <= NSWindow.Level.floating.rawValue else { continue }
            if let panel = child as? NSPanel, panel.isFloatingPanel {
                panel.isFloatingPanel = false
            }
            if child.level != targetLevel {
                child.level = targetLevel
            }
            if child.isVisible, parent.windowNumber > 0 {
                child.order(.above, relativeTo: parent.windowNumber)
            }
            syncChildWindowLevels(of: child, targetLevel: targetLevel, visited: &visited)
        }
    }

    static func animateOpening(_ window: NSWindow) {
        guard !window.isVisible, let content = window.contentView else { return }
        window.animationBehavior = .none
        animateOpening(content.superview ?? content)
    }

    static func animateOpening(_ view: NSView) {
        view.layer?.removeAnimation(forKey: openingKey)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        // Leave the final window frame and first responder available from the first keystroke.
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let scale: CGFloat = 0.965
        var start = CATransform3DMakeScale(scale, scale, 1)
        start.m41 = (0.5 - layer.anchorPoint.x) * layer.bounds.width * (1 - scale)
        start.m42 = (0.5 - layer.anchorPoint.y) * layer.bounds.height * (1 - scale)
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = NSValue(caTransform3D: start)
        zoom.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let opening = CAAnimationGroup()
        opening.animations = [zoom, fade]
        opening.duration = 0.18
        opening.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(opening, forKey: openingKey)
    }

    static func hideChild(_ child: NSWindow) {
        child.parent?.removeChildWindow(child)
        child.orderOut(nil)
        child.level = .normal
    }

    /// A singleton sheet can outlive the window that first presented it. End
    /// that relationship before attaching it to the newly focused Zshell
    /// window, otherwise AppKit keeps the sheet logically owned by the old
    /// window even when it is ordered to the front.
    static func presentSheet(_ sheet: NSWindow, on host: NSWindow) {
        guard sheet !== host else {
            sheet.makeKeyAndOrderFront(nil)
            return
        }

        if let parent = sheet.sheetParent, parent !== host {
            parent.endSheet(sheet)
            DispatchQueue.main.async { [weak sheet, weak host] in
                guard let sheet, let host,
                    sheet.sheetParent == nil,
                    host.isVisible,
                    !host.isMiniaturized
                else { return }
                host.beginSheet(sheet)
            }
        } else if sheet.sheetParent == nil {
            host.beginSheet(sheet)
        } else {
            sheet.makeKeyAndOrderFront(nil)
        }
    }

    static func position(
        _ child: NSWindow,
        relativeTo host: NSWindow,
        placement: Placement
    ) {
        let size = child.frame.size
        let hostFrame = host.frame
        let desiredY: CGFloat
        switch placement {
        case .centered:
            desiredY = hostFrame.midY - size.height / 2
        case .topCentered(let offset):
            desiredY = hostFrame.maxY - offset - size.height
        }
        let origin = NSPoint(
            x: clampedOrigin(
                desired: hostFrame.midX - size.width / 2,
                minimum: hostFrame.minX + 16,
                maximum: hostFrame.maxX - size.width - 16
            ),
            y: clampedOrigin(
                desired: desiredY,
                minimum: hostFrame.minY + 16,
                maximum: hostFrame.maxY - size.height - 16
            )
        )
        child.setFrameOrigin(origin)
    }

    private static func clampedOrigin(
        desired: CGFloat,
        minimum: CGFloat,
        maximum: CGFloat
    ) -> CGFloat {
        guard minimum <= maximum else { return desired }
        return min(max(desired, minimum), maximum)
    }

    private static func applicationWindow(owning window: NSWindow) -> NSWindow? {
        var current: NSWindow? = window
        var visited = Set<ObjectIdentifier>()
        while let candidate = current,
            visited.insert(ObjectIdentifier(candidate)).inserted
        {
            if isApplicationWindow(candidate),
                candidate.isVisible,
                !candidate.isMiniaturized
            {
                return candidate
            }
            current = candidate.sheetParent ?? candidate.parent
        }
        return nil
    }

    private static func isApplicationWindow(_ window: NSWindow) -> Bool {
        guard let identifier = window.identifier?.rawValue else { return false }
        return identifier == "settings" || identifier.hasPrefix("main")
    }
}
