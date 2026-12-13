"""Exercise the real update capsule's interrupted AppKit transitions."""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]

HARNESS = r'''
import AppKit
import ObjectiveC
import QuartzCore

extension NSWorkspace {
    @objc func updateProbeReduceMotion() -> Bool {
        ProcessInfo.processInfo.arguments.contains("--reduce-motion")
    }
}

@main
struct UpdateMotionProbe {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.updateProbeReduceMotion))!
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        let host = window.contentView!
        host.wantsLayer = true
        host.appearance = NSAppearance(named: .aqua)
        var clicks = 0
        let control = SettingsUpdateControl(action: { clicks += 1 }, cancel: {})
        control.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20),
            control.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func wait(_ seconds: Double) {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end { RunLoop.main.run(until: min(end, Date(timeIntervalSinceNow: 0.004))) }
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func animations(in layer: CALayer?) -> [String] {
            guard let layer else { return [] }
            return (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap { animations(in: $0) }
        }
        func present(_ title: String, busy: Bool = false, progress: Double? = nil,
                     cancel: Bool = false, discovery: Bool = false, completion: Bool = false, aura: Bool = false) {
            control.present(
                title: title, subtitle: nil, symbol: completion ? "checkmark" : "arrow.down", progress: progress,
                enabled: !busy, busy: busy, cancellable: cancel,
                discoveryWave: discovery, completionRipple: completion, persistentAura: aura)
            host.layoutSubtreeIfNeeded()
            control.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }
        func frame() -> NSRect { control.layer?.presentation()?.frame ?? control.frame }
        func serialized(_ frame: NSRect) -> [Double] {
            [frame.minX, frame.width, frame.maxX, frame.height]
        }

        let destination = URL(string: "https://example.com")!
        let feedbackLink = SettingsFeedbackLink(title: "Send Feedback", url: destination)
        let githubLink = SettingsFeedbackLink(title: "GitHub", brandIcon: "github-mark", url: destination)
        let giteeLink = SettingsFeedbackLink(title: "Gitee", brandIcon: "gitee", url: destination)
        let starLink = SettingsFeedbackLink(title: "Star", brandIcon: "github-mark", url: destination, compact: true)
        if #available(macOS 26, *) {
            precondition([feedbackLink, githubLink, giteeLink].allSatisfy {
                !descendants($0).contains { $0 is NSGlassEffectView }
            } && descendants(starLink).contains { $0 is NSGlassEffectView },
                         "Feedback destinations must stay flat while the GitHub Star action keeps Liquid Glass")
        }

        let action = control.subviews.compactMap { $0 as? NSButton }.first!
        let text = descendants(action).compactMap { $0 as? NSTextField }.first!
        present("Check for Updates")
        let target = text.convert(NSPoint(x: text.bounds.midX, y: text.bounds.midY), to: host)
        let button = host.hitTest(target) as? NSButton
        precondition(button === action, "Clicking the update title must target the action")
        button?.performClick(nil)
        precondition(clicks == 1, "Checking for updates must dispatch exactly once")
        precondition(animations(in: action.layer).contains("update.symbol.press") == !reduceMotion,
                     "Check must give immediate feedback unless Reduce Motion is on")
        for direction in [NSUserInterfaceLayoutDirection.rightToLeft, .leftToRight] {
            control.userInterfaceLayoutDirection = direction
            present("Check for Updates", aura: true)
            wait(0.03)
            let perimeter = control.layer!.sublayers!.flatMap { $0.sublayers ?? [] }.first {
                $0.name == "update.perimeter"
            }!
            let gradient = perimeter.sublayers!.compactMap { $0 as? CAGradientLayer }.first!
            precondition(!perimeter.isHidden && (perimeter.mask as? CAShapeLayer)?.path?.isEmpty == false,
                         "The idle check action must show a perimeter aura, including under Reduce Motion")
            precondition(gradient.type == .conic && gradient.bounds.width >= hypot(control.bounds.width, control.bounds.height),
                         "The rotating gradient must cover the whole outline")
            let rotation = gradient.animation(forKey: "update.perimeter.rotation") as? CABasicAnimation
            precondition((rotation != nil) == !reduceMotion
                         && animations(in: perimeter).contains("update.perimeter.breathe") == !reduceMotion,
                         "Reduce Motion must keep the aura static")
            if let rotation {
                precondition(rotation.duration == 4.8 && rotation.repeatCount == .infinity,
                             "The perimeter must flow continuously at the reference speed")
                precondition(((rotation.toValue as! NSNumber).doubleValue > 0) == (direction == .leftToRight),
                             "The perimeter must follow the reading direction")
                wait(0.08)
                let before = gradient.presentation()!.transform
                present("Check for Updates", aura: true)
                wait(0.01)
                let after = gradient.presentation()!.transform
                precondition(abs(before.m11 - after.m11) < 0.1 && abs(before.m12 - after.m12) < 0.1,
                             "Repeated state notifications must not restart the perimeter")
            }
            let auraTarget = text.convert(NSPoint(x: text.bounds.midX, y: text.bounds.midY), to: host)
            precondition(host.hitTest(auraTarget) === action, "The perimeter must preserve the action hit target")
            control.isHidden = true
            precondition(!animations(in: perimeter).contains("update.perimeter.rotation"),
                         "Hiding the update control must stop the perimeter")
            control.isHidden = false
            precondition(animations(in: perimeter).contains("update.perimeter.rotation") == !reduceMotion,
                         "Showing the update control must resume the perimeter")
            present("Restart to Finish Update", completion: true, aura: true)
            wait(0.03)
            precondition(!perimeter.isHidden, "The ready-to-restart action must retain the perimeter")
            present("Try Again")
            precondition(perimeter.isHidden && animations(in: perimeter).isEmpty,
                         "A failed check must clear the perimeter")
            present("Download Update", discovery: true)
            precondition(perimeter.isHidden, "An available download must not look completed")
            control.playPendingWave()
            wait(0.05)
            let layers = control.layer!.sublayers!
            let band = layers.flatMap { $0.sublayers ?? [] }.first {
                $0.animation(forKey: "update.transition.wave") != nil
            }
            precondition(control.hitTest(NSPoint(x: control.frame.midX, y: control.frame.midY)) === action,
                         "The update action must remain clickable during the discovery wave")
            if reduceMotion {
                precondition(band == nil, "Reduce Motion must suppress the wave")
                continue
            }
            guard let band, let wave = band.animation(forKey: "update.transition.wave") as? CABasicAnimation else {
                preconditionFailure("Discovery must start a wave")
            }
            let from = (wave.fromValue as! NSNumber).doubleValue
            let to = (wave.toValue as! NSNumber).doubleValue
            precondition((from < to) == (direction == .leftToRight)
                         && (band.transform.m11 < 0) == (direction == .rightToLeft),
                         "Both the crest and sweep must follow the reading direction")
            precondition((band.mask as? CAShapeLayer)?.path?.isEmpty == false
                         && layers.firstIndex(of: band.superlayer!)! < layers.firstIndex(of: action.layer!)!,
                         "The curved wave must remain behind the caption")
            if direction == .rightToLeft {
                wait(wave.duration + 0.05)
                precondition(band.superlayer == nil, "A finished wave must release its layer")
            }
        }
        let hasGrayMaterial = descendants(control).contains { $0 is NSVisualEffectView }
        wait(0.33)
        let start = frame()
        let anchor = control.layer!.anchorPoint
        present("Downloading Update — 40%", busy: true, progress: 0.4, cancel: true)
        let change = text.layer?.animation(forKey: "update.caption.transition")
        precondition(reduceMotion ? change == nil : (change as? CABasicAnimation)?.keyPath == "opacity",
                     "Only the new caption should fade in while the capsule resizes")
        precondition(!animations(in: action.layer).contains("update.symbol.transition"),
                     "An unchanged download symbol should remain steady")
        let goal = control.frame
        var frames: [[Double]] = []
        for _ in 0..<18 {
            wait(0.02)
            frames.append(serialized(frame()))
            host.layoutSubtreeIfNeeded()
            control.needsLayout = true
            control.layoutSubtreeIfNeeded()
        }
        let busyHasWave = animations(in: control.layer).contains("update.transition.wave")
        let textColor = text.textColor!.usingColorSpace(.sRGB)!
        let busyTextIsBlue = textColor.blueComponent > textColor.redComponent + 0.2
        let actionIsDisabled = !action.isEnabled
        var progressWidths: [Double] = []
        for progress in [0.05, 0.4, 1.0] {
            present("Downloading Update — \(Int(progress * 100))%", busy: true, progress: progress, cancel: true)
            precondition(text.layer?.animation(forKey: "update.caption.transition") == nil,
                         "Percentage changes must not restart the caption fade")
            wait(0.33)
            progressWidths.append(control.frame.width)
        }
        let reverseStart = frame()
        present("Download Update")
        let trailingActionAcceptsClick = control.hitTest(NSPoint(x: control.frame.maxX - 4, y: control.frame.midY)) === action
        let reverseGoal = control.frame
        var reverseFrames: [[Double]] = []
        for _ in 0..<18 {
            wait(0.02)
            reverseFrames.append(serialized(frame()))
        }
        present("Downloading Update — 40%", busy: true, progress: 0.4, cancel: true)
        wait(0.08)
        let interruption = frame()
        present("Download Update")
        wait(0.008)
        let resumed = frame()
        wait(0.35)
        present("Restart to Finish Update", completion: true)
        control.playPendingCompletionRipple()
        wait(0.03)
        let startedRipple = animations(in: control.layer).contains("update.completion.ripple")
        present("Checking for Updates", busy: true, cancel: true)
        wait(0.03)
        let interruptedRipple = animations(in: control.layer).contains("update.completion.ripple")
        precondition(animations(in: control.layer).contains("update.activity") == !reduceMotion,
                     "An indeterminate check must respect Reduce Motion")
        present("Download Update", discovery: true)
        control.playPendingWave()
        wait(0.03)
        present("Checking for Updates", busy: true, cancel: true)
        wait(0.04)
        present("Check for Updates")
        wait(0.45)
        let cleanAfterCancel = animations(in: control.layer).allSatisfy {
            !["update.transition.wave", "update.completion.ripple", "update.activity", "update.state.geometry",
              "update.perimeter.rotation", "update.perimeter.breathe"].contains($0)
        }
        present("Check for Updates", aura: true)
        window.orderOut(nil)
        wait(0.05)
        precondition(!animations(in: control.layer).contains("update.perimeter.rotation"),
                     "Closing the settings window must stop the perimeter")
        window.orderBack(nil)
        wait(0.05)
        precondition(animations(in: control.layer).contains("update.perimeter.rotation") == !reduceMotion,
                     "Reopening settings must resume the perimeter")
        control.removeFromSuperview()
        precondition(!animations(in: control.layer).contains("update.perimeter.rotation"),
                     "Removing the update pane must stop the perimeter")
        let cancelButton = control.subviews.compactMap { $0 as? NSButton }.last!
        let result: [String: Any] = [
            "reduceMotion": reduceMotion,
            "anchor": [anchor.x, anchor.y],
            "hasGrayMaterial": hasGrayMaterial,
            "start": serialized(start), "goal": serialized(goal), "frames": frames,
            "busyHasWave": busyHasWave, "busyTextIsBlue": busyTextIsBlue,
            "actionIsDisabled": actionIsDisabled,
            "progressWidths": progressWidths,
            "reverseStart": serialized(reverseStart), "reverseGoal": serialized(reverseGoal),
            "trailingActionAcceptsClick": trailingActionAcceptsClick,
            "reverseFrames": reverseFrames,
            "interruption": serialized(interruption), "resumed": serialized(resumed),
            "startedRipple": startedRipple, "interruptedRipple": interruptedRipple,
            "cleanAfterCancel": cleanAfterCancel, "cancelIsHidden": cancelButton.isHidden,
        ]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
    }
}
'''


class SettingsUpdateMotionTests(unittest.TestCase):
    def test_interrupted_state_changes_keep_the_trailing_edge_and_clear_effects(self):
        with tempfile.TemporaryDirectory(prefix="zshell-update-motion-", dir="/tmp") as temporary:
            root = Path(temporary)
            harness = root / "Probe.swift"
            harness.write_text(HARNESS)
            glass = root / "Glass.swift"
            pane_kit = (ROOT / "mac/zshell/Settings/SettingsPaneKit.swift").read_text()
            glass.write_text("import AppKit\n" + pane_kit[
                pane_kit.index("final class SettingsGlassBackground:"):pane_kit.index("enum SettingsRowSymbols")])
            binary = root / "probe"
            subprocess.run([
                "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                "-default-isolation", "MainActor", "-module-cache-path", str(root / "Modules"),
                str(ROOT / "mac/zshell/ScrollEdgeMotion.swift"),
                str(ROOT / "mac/zshell/Settings/SettingsNavigationMotion.swift"),
                str(ROOT / "mac/zshell/Settings/SettingsUpdateControl.swift"),
                str(glass), str(harness), "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            reduced = json.loads(subprocess.check_output([str(binary), "--reduce-motion"], text=True, timeout=20))
            self.assertTrue(reduced["reduceMotion"], reduced)
            self.assertFalse(reduced["startedRipple"], reduced)
            self.assertTrue(reduced["cleanAfterCancel"], reduced)
            result = json.loads(subprocess.check_output([str(binary)], text=True, timeout=20))
            self.assertFalse(result["hasGrayMaterial"], result)
            self.assertFalse(result["busyHasWave"], result)
            self.assertTrue(result["busyTextIsBlue"], result)
            self.assertTrue(result["actionIsDisabled"], result)
            self.assertLessEqual(max(result["progressWidths"]) - min(result["progressWidths"]), 1, result)
            self.assertTrue(result["cleanAfterCancel"], result)
            self.assertTrue(result["cancelIsHidden"], result)
            self.assertTrue(result["trailingActionAcceptsClick"], result)
            self.assertFalse(result["interruptedRipple"], result)
            if not result["reduceMotion"]:
                self.assertTrue(result["startedRipple"], result)
                start_x, _, trailing, height = result["start"]
                end_x = result["goal"][0]
                self.assertTrue(any(end_x + 1 < frame[0] < start_x - 1 for frame in result["frames"]), result)
                for frame in result["frames"]:
                    self.assertAlmostEqual(frame[2], trailing, delta=1, msg=result)
                    self.assertAlmostEqual(frame[3], height, delta=0.1, msg=result)
                self.assertAlmostEqual(result["frames"][-1][0], end_x, delta=1, msg=result)
                reverse_start = result["reverseStart"][0]
                reverse_end = result["reverseGoal"][0]
                self.assertTrue(any(reverse_start + 1 < frame[0] < reverse_end - 1
                                    for frame in result["reverseFrames"]), result)
                for frame in result["reverseFrames"]:
                    self.assertAlmostEqual(frame[2], trailing, delta=1, msg=result)
                self.assertAlmostEqual(result["interruption"][0], result["resumed"][0], delta=12, msg=result)


if __name__ == "__main__":
    unittest.main()
