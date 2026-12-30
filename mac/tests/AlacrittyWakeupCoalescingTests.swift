import AppKit
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
}

private func pumpMainRunLoop() {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}

@main
@MainActor
struct AlacrittyWakeupCoalescingTests {
    static func main() {
        do {
            try testMainQueueCoalescing()
            try testFollowUpWakeupAndPerHandleIsolation()
            try testUnregisterClearsPendingWakeup()
            print("PASS: Alacritty wakeup coalescing verified")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func testMainQueueCoalescing() throws {
        let registry = AlacrittyRegistry.shared
        let view = AlacrittyTerminalView(frame: .zero)
        let token = registry.nextToken()
        registry.register(view, for: token)
        defer { registry.unregister(token) }

        let baseline = view.logContentRevision
        let producerFinished = DispatchSemaphore(value: 0)
        // Hold the main thread while a background producer floods wakeup events
        // so all 500 calls overlap before the first main-queue delivery drains.
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0 ..< 500 {
                registry.enqueueWakeup(token: token)
            }
            producerFinished.signal()
        }
        try check(
            producerFinished.wait(timeout: .now() + 5) == .success,
            "Producer thread timed out flooding wakeups"
        )
        pumpMainRunLoop()
        try check(
            view.logContentRevision == baseline + 1,
            "Expected 500 blocked wakeups to coalesce into 1 delivery, got \(view.logContentRevision - baseline)"
        )

        // A wakeup arriving after drain must schedule a fresh main-thread delivery.
        registry.enqueueWakeup(token: token)
        pumpMainRunLoop()
        try check(
            view.logContentRevision == baseline + 2,
            "Expected post-drain wakeup to deliver once more, got \(view.logContentRevision - baseline)"
        )
    }

    private static func testFollowUpWakeupAndPerHandleIsolation() throws {
        let registry = AlacrittyRegistry()
        let viewA = AlacrittyTerminalView(frame: .zero)
        let viewB = AlacrittyTerminalView(frame: .zero)
        let tokenA = registry.nextToken()
        let tokenB = registry.nextToken()
        registry.register(viewA, for: tokenA)
        registry.register(viewB, for: tokenB)
        defer {
            registry.unregister(tokenA)
            registry.unregister(tokenB)
        }

        var queued: [@Sendable () -> Void] = []
        let capture: (@escaping @Sendable () -> Void) -> Void = { block in
            queued.append(block)
        }

        for _ in 0 ..< 500 {
            registry.enqueueWakeup(token: tokenA, dispatch: capture)
        }
        try check(queued.count == 1, "Expected 1 queued block for handle A, got \(queued.count)")

        // Coalescing is per handle, so handle B still receives its own delivery.
        registry.enqueueWakeup(token: tokenB, dispatch: capture)
        try check(queued.count == 2, "Expected handle B to queue independently, got \(queued.count)")

        queued.removeFirst()()
        try check(viewA.logContentRevision == 1, "Expected handle A to drain once")
        registry.enqueueWakeup(token: tokenA, dispatch: capture)
        try check(queued.count == 2, "Expected fresh wakeup for handle A after drain")

        queued.removeFirst()()
        queued.removeFirst()()
        try check(viewA.logContentRevision == 2, "Expected handle A to deliver follow-up wakeup")
        try check(viewB.logContentRevision == 1, "Expected handle B to drain once")
    }

    private static func testUnregisterClearsPendingWakeup() throws {
        let registry = AlacrittyRegistry()
        let view = AlacrittyTerminalView(frame: .zero)
        let token = registry.nextToken()
        registry.register(view, for: token)

        var queued: [@Sendable () -> Void] = []
        let capture: (@escaping @Sendable () -> Void) -> Void = { block in
            queued.append(block)
        }

        registry.enqueueWakeup(token: token, dispatch: capture)
        try check(queued.count == 1, "Expected initial wakeup to be queued")
        registry.unregister(token)

        // Delivery after unregister must be a no-op, and future wakeups must not enqueue.
        queued.removeFirst()()
        try check(view.logContentRevision == 0, "Unregistered view must not receive queued wakeup")
        registry.enqueueWakeup(token: token, dispatch: capture)
        try check(queued.isEmpty, "Unregistered handle must not enqueue wakeups")
    }
}
