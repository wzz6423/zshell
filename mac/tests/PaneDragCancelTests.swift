import AppKit
import Foundation
import ObjectiveC.runtime
@testable import zshell

private enum LocalMonitorSpy {
    static var activeMonitors = Set<ObjectIdentifier>()
    private static var isInstalled = false

    static func install() {
        guard !isInstalled,
            let addOriginal = class_getClassMethod(
                NSEvent.self, #selector(NSEvent.addLocalMonitorForEvents(matching:handler:))),
            let addReplacement = class_getClassMethod(
                NSEvent.self, #selector(NSEvent.zshell_paneSpyAddLocalMonitor(matching:handler:))),
            let removeOriginal = class_getClassMethod(
                NSEvent.self, #selector(NSEvent.removeMonitor(_:))),
            let removeReplacement = class_getClassMethod(
                NSEvent.self, #selector(NSEvent.zshell_paneSpyRemoveMonitor(_:)))
        else { fatalError("Failed to swizzle NSEvent local monitor methods") }
        method_exchangeImplementations(addOriginal, addReplacement)
        method_exchangeImplementations(removeOriginal, removeReplacement)
        isInstalled = true
    }
}

extension NSEvent {
    @objc fileprivate class func zshell_paneSpyAddLocalMonitor(
        matching mask: UInt64,
        handler block: @escaping @convention(block) (NSEvent) -> NSEvent?
    ) -> Any? {
        let monitor = zshell_paneSpyAddLocalMonitor(matching: mask, handler: block)
        if let monitor {
            LocalMonitorSpy.activeMonitors.insert(ObjectIdentifier(monitor as AnyObject))
        }
        return monitor
    }

    @objc fileprivate class func zshell_paneSpyRemoveMonitor(_ eventMonitor: Any) {
        LocalMonitorSpy.activeMonitors.remove(ObjectIdentifier(eventMonitor as AnyObject))
        zshell_paneSpyRemoveMonitor(eventMonitor)
    }
}

private enum CursorSpy {
    static var lastSetCursor: NSCursor?
    private static var isInstalled = false

    static func install() {
        guard !isInstalled,
            let original = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set)),
            let replacement = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.zshell_spySet))
        else { fatalError("Failed to swizzle NSCursor.set") }
        method_exchangeImplementations(original, replacement)
        isInstalled = true
    }
}

extension NSCursor {
    @objc fileprivate func zshell_spySet() {
        CursorSpy.lastSetCursor = self
        zshell_spySet()
    }
}

@main
@MainActor
struct PaneDragCancelTests {
    private static var checks = 0

    private static func check(_ condition: Bool, _ label: String) {
        checks += 1
        if !condition {
            print("FAIL \(label)")
            fflush(stdout)
        }
        precondition(condition, label)
    }

    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        LocalMonitorSpy.install()
        CursorSpy.install()

        let manager = TerminalManager()
        defer {
            manager.projects.forEach { $0.terminateAll() }
            manager.windowClosed()
        }
        let project = Project(fallbackName: "DragCancel", manager: manager, createInitialSession: false)
        let firstTab = PaneTab(content: .file(FileTab(path: "/tmp/first.txt")))
        let secondPane = Pane(content: .file(FileTab(path: "/tmp/second.txt")))
        firstTab.layout = .split(PaneSplit(axis: .horizontal, fraction: 0.5, first: firstTab.layout, second: .pane(secondPane)))
        project.append(firstTab)
        let sourcePane = firstTab.allPanes[0]
        let coordinator = TabSplitDragCoordinator()

        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 480, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 120))
        window.contentView = root
        let header = PaneHeaderNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        root.addSubview(header)
        defer { window.close() }

        var moves = 0
        var ends = 0
        var cancels = 0
        var focuses = 0
        header.configure(
            content: sourcePane.content,
            isFocused: true,
            allowsMove: true,
            focus: { focuses += 1 },
            onMove: { location in
                moves += 1
                coordinator.updatePaneDrag(
                    sourcePaneID: sourcePane.id,
                    sourceTabID: firstTab.id,
                    location: location,
                    in: project,
                    manager: manager
                )
            },
            onMoveEnded: { ends += 1 },
            onMoveCancelled: {
                cancels += 1
                coordinator.cancelPaneDrag()
                NSCursor.arrow.set()
            },
            onSplit: { _ in },
            onClose: {}
        )
        header.layoutSubtreeIfNeeded()
        window.orderBack(nil)

        guard let titleView = header.hitTest(NSPoint(x: 40, y: 15)) else {
            fatalError("Could not locate PaneHeaderTitleNSView via hitTest")
        }

        func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat = 15) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
        }

        func resetCounters() {
            moves = 0
            ends = 0
            cancels = 0
            focuses = 0
            CursorSpy.lastSetCursor = nil
        }

        func startDrag() {
            resetCounters()
            titleView.mouseDown(with: mouse(.leftMouseDown, x: 20))
            check(LocalMonitorSpy.activeMonitors.isEmpty, "mouseDown alone does not install an Escape monitor")
            titleView.mouseDragged(with: mouse(.leftMouseDragged, x: 32))
            check(
                moves == 1 && coordinator.paneDrag != nil && LocalMonitorSpy.activeMonitors.count == 1,
                "dragging past threshold starts pane drag and installs one Escape monitor")
            check(CursorSpy.lastSetCursor === NSCursor.closedHand, "active drag sets closedHand cursor")
        }

        // 1. Escape cancels drag, clears overlay state, removes monitor, resets cursor.
        startDrag()
        let escape = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)!
        NSApp.sendEvent(escape)
        check(cancels == 1 && ends == 0, "Escape fires onMoveCancelled once and not onMoveEnded")
        check(coordinator.paneDrag == nil, "Escape clears TabSplitDragCoordinator.paneDrag")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "Escape removes the local keyDown monitor")
        check(CursorSpy.lastSetCursor === NSCursor.arrow, "Escape resets cursor to arrow")
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 0 && focuses == 0, "stray mouseUp after Escape cancel is a no-op")

        // 2. Window didResignKey cancels drag cleanly.
        startDrag()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        check(cancels == 1 && ends == 0, "didResignKey fires onMoveCancelled once and not onMoveEnded")
        check(coordinator.paneDrag == nil, "didResignKey clears TabSplitDragCoordinator.paneDrag")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "didResignKey removes the local keyDown monitor")
        check(CursorSpy.lastSetCursor === NSCursor.arrow, "didResignKey resets cursor to arrow")
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 0 && focuses == 0, "stray mouseUp after didResignKey cancel is a no-op")

        // 3. Application didResignActive cancels drag cleanly.
        startDrag()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        check(cancels == 1 && ends == 0, "didResignActive fires onMoveCancelled once and not onMoveEnded")
        check(coordinator.paneDrag == nil, "didResignActive clears TabSplitDragCoordinator.paneDrag")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "didResignActive removes the local keyDown monitor")
        check(CursorSpy.lastSetCursor === NSCursor.arrow, "didResignActive resets cursor to arrow")
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 0 && focuses == 0, "stray mouseUp after didResignActive cancel is a no-op")

        // 4. Hiding header (viewDidHide) cancels drag cleanly.
        startDrag()
        header.isHidden = true
        check(cancels == 1 && ends == 0, "hiding header fires onMoveCancelled once and not onMoveEnded")
        check(coordinator.paneDrag == nil, "hiding header clears TabSplitDragCoordinator.paneDrag")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "hiding header removes the local keyDown monitor")
        check(CursorSpy.lastSetCursor === NSCursor.arrow, "hiding header resets cursor to arrow")
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 0 && focuses == 0, "stray mouseUp after hide cancel is a no-op")
        header.isHidden = false

        // 5. removeFromSuperview (viewWillMove(toWindow: nil)) cancels drag cleanly.
        startDrag()
        header.removeFromSuperview()
        check(cancels == 1 && ends == 0, "removeFromSuperview fires onMoveCancelled once and not onMoveEnded")
        check(coordinator.paneDrag == nil, "removeFromSuperview clears TabSplitDragCoordinator.paneDrag")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "removeFromSuperview removes the local keyDown monitor")
        check(CursorSpy.lastSetCursor === NSCursor.arrow, "removeFromSuperview resets cursor to arrow")
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 0 && focuses == 0, "stray mouseUp after removeFromSuperview cancel is a no-op")
        root.addSubview(header)

        // 6. Normal mouseUp ends drag cleanly and removes monitor.
        startDrag()
        titleView.mouseUp(with: mouse(.leftMouseUp, x: 32))
        check(ends == 1 && cancels == 0, "mouseUp fires onMoveEnded once and not onMoveCancelled")
        check(LocalMonitorSpy.activeMonitors.isEmpty, "mouseUp removes the local keyDown monitor")
        coordinator.cancelPaneDrag()

        // 7. Idle lifecycle events never fire onMoveCancelled.
        resetCounters()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        header.isHidden = true
        header.isHidden = false
        header.removeFromSuperview()
        check(cancels == 0 && LocalMonitorSpy.activeMonitors.isEmpty, "idle events never fire onMoveCancelled")

        print("Pane drag cancellation: \(checks) passed, 0 failed")
    }
}
