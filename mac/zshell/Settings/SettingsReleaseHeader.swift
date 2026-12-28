import AppKit
import MetalKit

final class SettingsReleaseHeader: NSView, MTKViewDelegate {
    private struct Stroke {
        var point: CGPoint
        var velocity: CGVector
        var energy: Double
    }

    private struct StaticFrameSignature: Equatable {
        let size: CGSize
        let dark: Bool
        let highContrast: Bool
        let reduced: Bool
    }

    private struct Renderer {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState

        static let shared = Task<Renderer?, Never> {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                let url = Bundle.main.url(forResource: "FullBleedBrushstroke", withExtension: "metal", subdirectory: "SettingsArtwork"),
                let source = try? String(contentsOf: url, encoding: .utf8),
                let library = try? await device.makeLibrary(source: source, options: nil)
            else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "brushstrokeVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "fullBleedBrushstroke")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            guard let pipeline = try? await device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
            return Renderer(queue: queue, pipeline: pipeline)
        }
    }

    private let title: String
    private var renderer: Renderer?
    private var canvas: MTKView?
    private var glyphs: MTLTexture?
    private var started: CFTimeInterval?
    private var previousFrame: CFTimeInterval = 0
    private var previousSample: (point: CGPoint, time: TimeInterval)?
    private var velocity = CGVector.zero
    private var strokes: [Stroke] = []
    private var showFallback = false
    private var staticFrameSignature: StaticFrameSignature?
    private var hasRenderedFrame = false
    var hasRenderer: Bool { renderer != nil }

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        setAccessibilityElement(false)
        heightAnchor.constraint(equalToConstant: 132).isActive = true
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateMotion), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        Task { [weak self] in
            let renderer = await Renderer.shared.value
            guard let self else { return }
            guard let renderer else {
                showFallback = true
                needsDisplay = true
                return
            }
            self.renderer = renderer
            let canvas = MTKView(frame: bounds, device: renderer.queue.device)
            canvas.isPaused = true
            canvas.layer?.isOpaque = false
            canvas.clearColor = MTLClearColorMake(0, 0, 0, 0)
            canvas.preferredFramesPerSecond = 60
            canvas.autoresizingMask = [.width, .height]
            canvas.setAccessibilityElement(false)
            canvas.delegate = self
            self.canvas = canvas
            addSubview(canvas)
            updateMotion()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        if let window {
            center.addObserver(self, selector: #selector(updateMotion), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(updateMotion), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(updateMotion), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(updateMotion), name: NSApplication.didBecomeActiveNotification, object: NSApp)
            center.addObserver(self, selector: #selector(updateMotion), name: NSApplication.didResignActiveNotification, object: NSApp)
            if let clip = enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                center.addObserver(self, selector: #selector(updateMotion), name: NSView.boundsDidChangeNotification, object: clip)
                // Observe frame changes along the ancestor chain up to documentView (right below clip)
                // because Auto Layout may post documentView's frame change before repositioning self or
                // an intermediate container row (e.g., SettingsReleaseRow).
                var ancestor: NSView? = self
                while let view = ancestor, view !== clip {
                    view.postsFrameChangedNotifications = true
                    center.addObserver(self, selector: #selector(updateMotion), name: NSView.frameDidChangeNotification, object: view)
                    ancestor = view.superview
                }
            }
        }
        updateMotion()
    }

    override func layout() {
        super.layout()
        updateMotion()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateMotion()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateMotion()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMotion()
    }

    private var visible: Bool {
        // Intersect with bounds because macOS 14+ views default to clipsToBounds = false,
        // so visibleRect can still hold the enclosing clip view rect when scrolled offscreen.
        window?.occlusionState.contains(.visible) == true
            && !isHiddenOrHasHiddenAncestor
            && !visibleRect.intersection(bounds).isEmpty
    }

    private var active: Bool {
        NSApp?.isActive == true && window?.isKeyWindow == true
    }

    private var currentStaticSignature: StaticFrameSignature? {
        guard let canvas else { return nil }
        let size = canvas.drawableSize
        guard size.width > 0, size.height > 0, !bounds.isEmpty else { return nil }
        return StaticFrameSignature(
            size: size,
            dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
            highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    @objc private func updateMotion() {
        guard let canvas else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let onscreen = visible
        let shouldAnimate = onscreen && !reduced && active
        canvas.isPaused = !shouldAnimate
        if canvas.isPaused {
            previousSample = nil
            strokes.removeAll(keepingCapacity: true)
        }
        if onscreen && !shouldAnimate, let signature = currentStaticSignature,
            !hasRenderedFrame || signature != staticFrameSignature
        {
            canvas.draw()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        updateMotion()
    }

    override func mouseExited(with event: NSEvent) { previousSample = nil }

    override func mouseMoved(with event: NSEvent) {
        guard canvas?.isPaused == false, !bounds.isEmpty else { return }
        let location = convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: location.x / bounds.width, y: 1 - location.y / bounds.height)
        if let previousSample {
            let interval = max(event.timestamp - previousSample.time, 1.0 / 240)
            velocity.dx = velocity.dx * 0.35 + min(4.5, max(-4.5, (point.x - previousSample.point.x) / interval)) * 0.65
            velocity.dy = velocity.dy * 0.35 + min(4.5, max(-4.5, (point.y - previousSample.point.y) / interval)) * 0.65
        } else {
            velocity = .zero
        }
        previousSample = (point, event.timestamp)
        let speed = hypot(velocity.dx, velocity.dy)
        var direction =
            speed > 0.08
            ? CGVector(dx: velocity.dx / max(speed, 0.75), dy: velocity.dy / max(speed, 0.75))
            : CGVector(dx: 0.42, dy: -0.38)
        var energy = min(1, 0.76 + speed * 0.14)
        if let last = strokes.last, hypot(last.point.x - point.x, last.point.y - point.y) < 0.016 {
            direction.dx = last.velocity.dx * 0.35 + direction.dx * 0.65
            direction.dy = last.velocity.dy * 0.35 + direction.dy * 0.65
            energy = max(last.energy, energy)
            strokes.removeLast()
        }
        if strokes.count == 16 { strokes.removeFirst() }
        strokes.append(Stroke(point: point, velocity: direction, energy: energy))
    }

    private func advanceStrokes(by interval: TimeInterval) {
        guard !strokes.isEmpty else { return }
        let energyDecay = exp(-interval * 2.55)
        let velocityDecay = exp(-interval * 4.5)
        for index in strokes.indices {
            var stroke = strokes[index]
            stroke.point.x += stroke.velocity.dx * interval * 0.028
            stroke.point.y += stroke.velocity.dy * interval * 0.028
            stroke.velocity.dx *= velocityDecay
            stroke.velocity.dy *= velocityDecay
            stroke.energy *= energyDecay
            strokes[index] = stroke
        }
        strokes.removeAll { $0.energy < 0.012 }
    }

    private func drawTitle() {
        let size = min(max(bounds.height * 0.31, 22), 44)
        let base = NSFont.systemFont(ofSize: size, weight: .black)
        let font = NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size) ?? base
        let text = NSAttributedString(string: title, attributes: [.font: font, .kern: -0.7, .foregroundColor: NSColor.white])
        let ratio = min(1, bounds.width * 0.80 / max(1, text.size().width))
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: bounds.height * 0.585)
        transform.scale(by: ratio)
        transform.concat()
        text.draw(at: NSPoint(x: -text.size().width / 2, y: -text.size().height / 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showFallback else { return }
        NSGradient(colors: [
            NSColor(srgbRed: 0.07, green: 0.37, blue: 0.18, alpha: 1),
            NSColor(srgbRed: 0.16, green: 0.53, blue: 0.25, alpha: 1), .clear,
        ])?.draw(in: bounds, angle: -90)
        drawTitle()
    }

    private func glyphTexture(for canvas: MTKView) -> MTLTexture? {
        let width = Int(canvas.drawableSize.width)
        let height = Int(canvas.drawableSize.height)
        guard width > 0, height > 0, !bounds.isEmpty else { return nil }
        if let glyphs, glyphs.width == width, glyphs.height == height { return glyphs }
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        guard let texture = canvas.device?.makeTexture(descriptor: description),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let data = context.data
        else { return nil }
        context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawTitle()
        NSGraphicsContext.restoreGraphicsState()
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width)
        glyphs = texture
        return texture
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        staticFrameSignature = nil
        if view.isPaused { needsLayout = true }
    }

    func draw(in view: MTKView) {
        guard visible else {
            updateMotion()
            return
        }
        guard let renderer, let glyphs = glyphTexture(for: view), let pass = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable, let buffer = renderer.queue.makeCommandBuffer(),
            let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        let now = CACurrentMediaTime()
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isStatic = reduced || !active
        // Start static unfocused frames at full reveal so they never render clipped at 22%
        // or snap back when the window later gains focus.
        if started == nil { started = isStatic ? now - 0.72 : now }
        let time = reduced ? 0 : now - (started ?? now)
        let reveal = reduced ? 1 : 1 - pow(max(0, 1 - time / 0.72), 3)
        advanceStrokes(by: min(now - previousFrame, 0.05))
        previousFrame = now
        var parameters: [Float] = [
            Float(bounds.width), Float(bounds.height), Float(time), Float(reveal),
            effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 1 : 0,
            NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1 : 0, Float(strokes.count),
        ]
        for stroke in strokes {
            parameters.append(contentsOf: [
                Float(stroke.point.x * bounds.width), Float(stroke.point.y * bounds.height),
                Float(stroke.velocity.dx), Float(stroke.velocity.dy), Float(stroke.energy),
            ])
        }
        encoder.setRenderPipelineState(renderer.pipeline)
        encoder.setFragmentTexture(glyphs, index: 0)
        encoder.setFragmentBytes(parameters, length: MemoryLayout<Float>.stride * parameters.count, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
        hasRenderedFrame = true
        staticFrameSignature = currentStaticSignature
    }
}
