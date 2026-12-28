//
//  SettingsDraggableGlassLens.swift
//  zshell
//

import AppKit
import Metal
import QuartzCore
import simd

/// Pure geometry and drag-physics math for draggable glass card selectors.
/// Ported from Zisla's `DraggableGlassSelectionGeometry` so Zshell's Settings
/// appearance picker shares the same drag feel, interpolation, and edge damping.
nonisolated enum SettingsDraggableGlassGeometry {
    struct LensLayout: Equatable, Sendable {
        let centerX: CGFloat
        let width: CGFloat
    }

    /// Resolves the option index corresponding to a horizontal pointer location.
    /// Works identically in left-to-right and right-to-left layouts because
    /// measured frames already reflect visual placement in the selector space.
    static func targetIndex(forLocationX x: CGFloat, frames: [CGRect]) -> Int? {
        guard !frames.isEmpty else { return nil }
        if let direct = frames.firstIndex(where: { x >= $0.minX && x <= $0.maxX }) {
            return direct
        }
        return frames.indices.min { lhs, rhs in
            abs(x - frames[lhs].midX) < abs(x - frames[rhs].midX)
        }
    }

    /// Fallback proportional segment index when measured frames are unavailable.
    static func fallbackIndex(
        forLocationX x: CGFloat,
        totalWidth: CGFloat,
        optionCount: Int,
        isRightToLeft: Bool = false
    ) -> Int? {
        guard optionCount > 0, totalWidth > 0 else { return nil }
        let normalized = min(max(x / totalWidth, 0), 0.999_999)
        let directed = isRightToLeft ? 1 - normalized : normalized
        return min(max(Int(directed * CGFloat(optionCount)), 0), optionCount - 1)
    }

    /// Preserves the pointer's grab offset when pressing inside the target option
    /// so the lens lifts in place without jumping.
    static func grabOffset(startX: CGFloat, selectedFrame: CGRect) -> CGFloat {
        guard startX >= selectedFrame.minX, startX <= selectedFrame.maxX else { return 0 }
        return startX - selectedFrame.midX
    }

    /// Asymptotic rubber-band damping bounded strictly within `(-limit, +limit)`.
    static func rubberBand(_ delta: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0, delta != 0 else { return 0 }
        let damped = limit * (1 - exp(-abs(delta) / (limit * 2.5)))
        return delta >= 0 ? damped : -damped
    }

    /// Computes continuous lens center and linearly interpolated width across
    /// options, with elastic rubber-band resistance past the outer edges.
    static func interpolatedLens(
        forCenterX desiredCenterX: CGFloat,
        frames: [CGRect],
        rubberBandLimit: CGFloat = 8
    ) -> LensLayout? {
        guard !frames.isEmpty else { return nil }
        let visualFrames = frames.sorted { $0.midX < $1.midX }
        guard visualFrames.count > 1 else {
            let only = visualFrames[0]
            return LensLayout(
                centerX: only.midX + rubberBand(desiredCenterX - only.midX, limit: rubberBandLimit),
                width: only.width
            )
        }
        let first = visualFrames[0]
        if desiredCenterX <= first.midX {
            return LensLayout(
                centerX: first.midX + rubberBand(desiredCenterX - first.midX, limit: rubberBandLimit),
                width: first.width
            )
        }
        let last = visualFrames[visualFrames.count - 1]
        if desiredCenterX >= last.midX {
            return LensLayout(
                centerX: last.midX + rubberBand(desiredCenterX - last.midX, limit: rubberBandLimit),
                width: last.width
            )
        }
        for index in 0 ..< (visualFrames.count - 1) {
            let left = visualFrames[index]
            let right = visualFrames[index + 1]
            if desiredCenterX >= left.midX, desiredCenterX <= right.midX {
                let span = right.midX - left.midX
                let t = span > 0 ? min(max((desiredCenterX - left.midX) / span, 0), 1) : 0
                return LensLayout(
                    centerX: desiredCenterX,
                    width: left.width + (right.width - left.width) * t
                )
            }
        }
        return LensLayout(centerX: last.midX, width: last.width)
    }

    /// Area-preserving subtle horizontal stretch while dragging quickly.
    static func velocityStretch(
        deltaX: CGFloat,
        reduceMotion: Bool,
        maxStretch: CGFloat = 0.06
    ) -> CGSize {
        guard !reduceMotion, maxStretch > 0 else { return CGSize(width: 1, height: 1) }
        let magnitude = abs(deltaX)
        guard magnitude > 0 else { return CGSize(width: 1, height: 1) }
        let amount = maxStretch * min(magnitude / 24, 1)
        let scaleX = 1 + amount
        return CGSize(width: scaleX, height: 1 / sqrt(scaleX))
    }
}

/// Optical refraction parameters for the chromatic Liquid Glass lens.
nonisolated enum SettingsDraggableGlassOpticalParameters {
    struct OpticalParameters: Equatable, Sendable {
        let radius: CGFloat
        let depth: CGFloat
        let bend: CGFloat
        let split: CGFloat
        let zoom: CGFloat
    }

    static func parameters(
        for size: CGSize,
        cornerRadius: CGFloat?,
        lift: CGFloat
    ) -> OpticalParameters {
        let clampedLift = min(max(lift, 0), 1)
        let minor = max(1, min(size.width, size.height))
        let radius = min(cornerRadius ?? (minor * 0.5), minor * 0.5)
        let depth = min(minor * 0.30, 18)
        let bend = depth * 0.85 * clampedLift
        let split: CGFloat = 0.72 * clampedLift
        let zoom: CGFloat = 1 + (minor > 64 ? 0.03 : 0.06) * clampedLift
        return OpticalParameters(radius: radius, depth: depth, bend: bend, split: split, zoom: zoom)
    }

    static func maximumSampleOffset(
        for size: CGSize,
        cornerRadius: CGFloat?,
        lift: CGFloat
    ) -> CGSize {
        let params = parameters(for: size, cornerRadius: cornerRadius, lift: lift)
        let refractionOffset = params.bend * (1 + params.split)
        return CGSize(
            width: size.width * 0.5 * (1 - 1 / params.zoom) + refractionOffset,
            height: size.height * 0.5 * (1 - 1 / params.zoom) + refractionOffset
        )
    }
}

/// Analytical damped harmonic oscillator matching SwiftUI's `Spring(response:dampingFraction:)`.
nonisolated struct SettingsDraggableGlassSpring: Equatable, Sendable {
    var value: CGFloat
    var velocity: CGFloat = 0

    mutating func step(to target: CGFloat, response: CGFloat, dampingFraction: CGFloat, dt rawDT: TimeInterval) {
        guard response > 0 else {
            snap(to: target)
            return
        }
        let dt = CGFloat(min(max(rawDT, 1.0 / 240.0), 1.0 / 20.0))
        let omega0 = (2 * .pi) / response
        let zeta = max(0.001, dampingFraction)
        let x0 = value - target
        let v0 = velocity

        if zeta < 1 - 1e-4 {
            let omegaD = omega0 * sqrt(1 - zeta * zeta)
            let decay = exp(-zeta * omega0 * dt)
            let cosTerm = cos(omegaD * dt)
            let sinTerm = sin(omegaD * dt)
            let c1 = x0
            let c2 = (v0 + zeta * omega0 * x0) / omegaD
            let nextX = decay * (c1 * cosTerm + c2 * sinTerm)
            let nextV =
                decay
                * ((-zeta * omega0 * c1 + omegaD * c2) * cosTerm
                    + (-zeta * omega0 * c2 - omegaD * c1) * sinTerm)
            value = target + nextX
            velocity = nextV
        } else if zeta > 1 + 1e-4 {
            let root = sqrt(zeta * zeta - 1)
            let r1 = -omega0 * (zeta - root)
            let r2 = -omega0 * (zeta + root)
            let c2 = (v0 - r1 * x0) / (r2 - r1)
            let c1 = x0 - c2
            let e1 = exp(r1 * dt)
            let e2 = exp(r2 * dt)
            value = target + c1 * e1 + c2 * e2
            velocity = c1 * r1 * e1 + c2 * r2 * e2
        } else {
            let decay = exp(-omega0 * dt)
            let c1 = x0
            let c2 = v0 + omega0 * x0
            value = target + decay * (c1 + c2 * dt)
            velocity = decay * (c2 - omega0 * (c1 + c2 * dt))
        }
    }

    func isSettled(at target: CGFloat, valueTolerance: CGFloat, velocityTolerance: CGFloat) -> Bool {
        abs(value - target) <= valueTolerance && abs(velocity) <= velocityTolerance
    }

    mutating func snap(to target: CGFloat) {
        value = target
        velocity = 0
    }
}

/// Shared Metal pipeline for Zisla's chromatic Liquid Glass lens shader.
@MainActor
final class SettingsDraggableGlassLensRenderer {
    /// Strictly 4/8/16-byte aligned uniform block matching the MSL struct below.
    struct Uniforms {
        var snapshotOrigin: SIMD2<Float>
        var snapshotSize: SIMD2<Float>
        var lensRect: SIMD4<Float>
        var backdropAndDark: SIMD4<Float>
        var opticsA: SIMD4<Float>
        var opticsB: SIMD4<Float>
    }

    static let shared: SettingsDraggableGlassLensRenderer? = SettingsDraggableGlassLensRenderer()

    static var isAvailable: Bool {
        shared != nil
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let vertexFunction = library.makeFunction(name: "zshell_draggable_glass_lens_vertex"),
            let fragmentFunction = library.makeFunction(name: "zshell_draggable_glass_lens_fragment")
        else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.colorAttachments[0].isBlendingEnabled = false

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
            let sampler = device.makeSamplerState(descriptor: samplerDescriptor)
        else { return nil }

        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.sampler = sampler
    }

    func encode(
        into commandBuffer: MTLCommandBuffer,
        target: MTLTexture,
        snapshot: MTLTexture,
        uniforms: Uniforms
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniformCopy = uniforms
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(snapshot, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentBytes(&uniformCopy, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    func render(into layer: CAMetalLayer, snapshot: MTLTexture, uniforms: Uniforms) {
        guard let drawable = layer.nextDrawable(),
            let commandBuffer = queue.makeCommandBuffer()
        else { return }
        encode(into: commandBuffer, target: drawable.texture, snapshot: snapshot, uniforms: uniforms)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private var textureStorageMode: MTLStorageMode {
        device.supportsFamily(.apple1) ? .shared : .managed
    }

    /// Synchronous offscreen render helper used by pixel-level regression tests.
    func renderOffscreen(
        snapshot: MTLTexture,
        uniforms: Uniforms,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = textureStorageMode
        guard let target = device.makeTexture(descriptor: descriptor),
            let commandBuffer = queue.makeCommandBuffer()
        else { return nil }

        encode(into: commandBuffer, target: target, snapshot: snapshot, uniforms: uniforms)
        if target.storageMode == .managed, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        target.getBytes(
            &pixels,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        return pixels
    }

    func makeTexture(bgraPixels: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = textureStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: bgraPixels,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    private static let shaderSource = #"""
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float2 snapshotOrigin;
            float2 snapshotSize;
            float4 lensRect;
            float4 backdropAndDark;
            float4 opticsA; // scale, radius, depth, bend
            float4 opticsB; // split, zoom, lift, reserved
        };

        struct VertexOut {
            float4 position [[position]];
        };

        vertex VertexOut zshell_draggable_glass_lens_vertex(uint vertexID [[vertex_id]]) {
            constexpr float2 corners[3] = {
                float2(-1.0, -1.0),
                float2(3.0, -1.0),
                float2(-1.0, 3.0),
            };
            VertexOut out;
            out.position = float4(corners[vertexID], 0.0, 1.0);
            return out;
        }

        static inline float4 sampleSnapshot(
            texture2d<float> snapshot,
            sampler linearSampler,
            float2 point,
            float2 origin,
            float2 size
        ) {
            float2 safeSize = max(size, float2(1.0));
            float2 uv = (point - origin) / safeSize;
            if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
                return float4(0.0);
            }
            return snapshot.sample(linearSampler, uv);
        }

        fragment half4 zshell_draggable_glass_lens_fragment(
            VertexOut in [[stage_in]],
            texture2d<float> snapshot [[texture(0)]],
            sampler linearSampler [[sampler(0)]],
            constant Uniforms& uniforms [[buffer(0)]]
        ) {
            float scale = max(uniforms.opticsA.x, 1.0);
            float radius = uniforms.opticsA.y;
            float depth = uniforms.opticsA.z;
            float bend = uniforms.opticsA.w;
            float split = uniforms.opticsB.x;
            float zoom = uniforms.opticsB.y;
            float lift = clamp(uniforms.opticsB.z, 0.0, 1.0);
            float3 backdrop = uniforms.backdropAndDark.xyz;
            float darkMode = uniforms.backdropAndDark.w;

            float overlayAlpha = clamp(lift / 0.20, 0.0, 1.0);
            if (overlayAlpha <= 0.001) {
                return half4(0.0h);
            }

            float2 position = in.position.xy / scale;
            float2 center = uniforms.lensRect.xy;
            float2 size = max(uniforms.lensRect.zw, float2(1.0));
            float2 halfSize = size * 0.5;
            float r = clamp(radius, 0.0, min(halfSize.x, halfSize.y));

            float2 from = position - center;
            float2 q = abs(from) - halfSize + r;
            float edge = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;

            // Soft floating drop shadow around the lifted lens (downward in top-down coords).
            float2 shadowFrom = position - (center + float2(0.0, 3.0));
            float2 sq = abs(shadowFrom) - halfSize + r;
            float shadowEdge = length(max(sq, 0.0)) + min(max(sq.x, sq.y), 0.0) - r;
            float shadowAlpha = shadowEdge > 0.0
                ? exp(-shadowEdge * 0.28) * (darkMode > 0.5 ? 0.26 : 0.10) * lift
                : 0.0;
            half4 shadowOnly = half4(0.0h, 0.0h, 0.0h, half(shadowAlpha));

            if (edge >= 1.0) {
                return shadowOnly * half(overlayAlpha);
            }

            // Smooth outward bevel direction turned around each corner.
            float turn = clamp(max(r, depth), 0.0, min(halfSize.x, halfSize.y));
            float2 roundVec = abs(from) - halfSize + turn;
            float2 signs = float2(from.x >= 0.0 ? 1.0 : -1.0, from.y >= 0.0 ? 1.0 : -1.0);
            float2 outDir;
            if (roundVec.x > 0.0 && roundVec.y > 0.0) {
                outDir = signs * normalize(roundVec);
            } else if (roundVec.x > roundVec.y) {
                outDir = float2(signs.x, 0.0);
            } else {
                outDir = float2(0.0, signs.y);
            }

            // Convex bevel displacement profile: zero in the optical center, steep at the rim.
            float x = clamp(-edge / max(depth, 0.001), 0.0, 1.0);
            float pull = bend * (1.0 - sqrt((2.0 - x) * x));
            float2 base = center + from / max(zoom, 0.001) - outDir * pull;
            float2 spread = outDir * pull * split;
            float3 color;
            float3 channelAlpha;
            if (dot(spread, spread) < 0.04) {
                float4 s = sampleSnapshot(snapshot, linearSampler, base, uniforms.snapshotOrigin, uniforms.snapshotSize);
                color = s.rgb;
                channelAlpha = s.aaa;
            } else {
                // Filter alpha with each color channel so dark glyphs split cleanly at the bevel.
                float4 a = sampleSnapshot(snapshot, linearSampler, base + spread, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 b = sampleSnapshot(snapshot, linearSampler, base + spread * 0.6667, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 c = sampleSnapshot(snapshot, linearSampler, base + spread * 0.3333, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 d = sampleSnapshot(snapshot, linearSampler, base, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 e = sampleSnapshot(snapshot, linearSampler, base - spread * 0.3333, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 f = sampleSnapshot(snapshot, linearSampler, base - spread * 0.6667, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float4 g = sampleSnapshot(snapshot, linearSampler, base - spread, uniforms.snapshotOrigin, uniforms.snapshotSize);
                float2 red = (a.ra + b.ra * 0.6667 + c.ra * 0.3333) * 0.5;
                float2 green = (b.ga * 0.3333 + c.ga * 0.6667 + d.ga + e.ga * 0.6667 + f.ga * 0.3333) / 3.0;
                float2 blue = (e.ba * 0.3333 + f.ba * 0.6667 + g.ba) * 0.5;
                color = float3(red.x, green.x, blue.x);
                channelAlpha = float3(red.y, green.y, blue.y);
            }

            float3 shown = color + backdrop * (1.0 - channelAlpha);

            // Optical glass clarity and chromatic saturation boost (Rec.709 luma).
            float clarity = mix(1.0, darkMode > 0.5 ? 1.10 : 1.03, lift);
            shown = clamp(shown * clarity, 0.0, 1.0);
            float grey = dot(shown, float3(0.2126, 0.7152, 0.0722));
            float saturation = mix(1.0, 1.65, lift);
            shown = clamp(mix(float3(grey), shown, saturation), 0.0, 1.0);

            // Pure-white Fresnel key light (upper-left) and echo fill light (lower-right).
            float rimLine = clamp(1.0 + edge / 1.4, 0.0, 1.0);
            float rimGlow = clamp(1.0 + edge / max(2.2, 0.09 * min(size.x, size.y)), 0.0, 1.0);
            float keyLight = clamp(dot(outDir, float2(-0.7071, -0.7071)), 0.0, 1.0);
            float fillLight = clamp(dot(outDir, float2(0.7071, 0.7071)), 0.0, 1.0);
            float rimStrength = (darkMode > 0.5 ? 0.52 : 0.70) * lift;
            float lit = rimStrength * (0.30 + 0.70 * max(keyLight, 0.60 * fillLight))
                * max(rimLine * rimLine, 0.42 * rimGlow * rimGlow);

            float cover = clamp(0.5 - edge, 0.0, 1.0);
            float3 glass = mix(shown, float3(1.0), lit);

            // Subtle hairline contour keeps clear glass edges legible on bright backgrounds.
            float contour = clamp(1.0 - abs(edge + 0.45) / 0.65, 0.0, 1.0)
                * (darkMode > 0.5 ? 0.18 : 0.11) * lift;
            glass = mix(glass, darkMode > 0.5 ? float3(1.0) : float3(0.0), contour);

            half4 insideColor = half4(half3(glass), 1.0h);
            return mix(shadowOnly, insideColor, half(cover)) * half(overlayAlpha);
        }
        """#
}

/// Non-interactive Metal overlay that renders the lifted chromatic glass lens
/// above a card row using a snapshot of the row's resting previews and labels.
final class SettingsDraggableGlassLensView: NSView {
    /// Bleed leaves room around the picker for lens expansion, velocity stretch,
    /// rubber-band overscroll, and the floating drop shadow without clipping.
    static let bleedX: CGFloat = 48
    static let bleedY: CGFloat = 36

    private let renderer = SettingsDraggableGlassLensRenderer.shared
    private var snapshotTexture: MTLTexture?
    private(set) var capturedSourceSize: CGSize = .zero
    private(set) var snapshotCaptureCount = 0
    private var snapshotOriginTopDown: CGPoint = .zero
    private var backdropColor = SIMD3<Float>(repeating: 0.145)
    private var renderScale: CGFloat = 2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .never
        wantsLayer = true
        if let metalLayer = layer as? CAMetalLayer, let renderer {
            metalLayer.device = renderer.device
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.isOpaque = false
            metalLayer.framebufferOnly = true
        }
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        renderer == nil ? CALayer() : CAMetalLayer()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var hasSnapshot: Bool {
        snapshotTexture != nil
    }

    @discardableResult
    func captureSnapshot(of sourceView: NSView, appearance: NSAppearance) -> Bool {
        guard let renderer, let metalLayer = layer as? CAMetalLayer else { return false }
        let sourceBounds = sourceView.bounds
        guard sourceBounds.width > 1, sourceBounds.height > 1 else { return false }

        let colorSpace = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let scale = max(1, window?.backingScaleFactor ?? 2)
        renderScale = scale
        metalLayer.colorspace = colorSpace
        metalLayer.contentsScale = scale

        guard let rep = sourceView.bitmapImageRepForCachingDisplay(in: sourceBounds) else { return false }
        appearance.performAsCurrentDrawingAppearance {
            sourceView.cacheDisplay(in: sourceBounds, to: rep)
        }
        guard let cgImage = rep.cgImage else { return false }

        let pixelWidth = max(1, Int((sourceBounds.width * scale).rounded()))
        let pixelHeight = max(1, Int((sourceBounds.height * scale).rounded()))
        let bytesPerRow = pixelWidth * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard
            let context = CGContext(
                data: &buffer,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        else { return false }

        // Draw into the display color space in tightly packed BGRA8 so colors match the window.
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let texture = buffer.withUnsafeBytes { bytes in
            renderer.makeTexture(
                bgraPixels: bytes.baseAddress!,
                width: pixelWidth,
                height: pixelHeight,
                bytesPerRow: bytesPerRow
            )
        }
        guard let texture else { return false }

        snapshotTexture = texture
        capturedSourceSize = sourceBounds.size
        updateSnapshotOrigin(from: sourceView)

        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        backdropColor = Self.resolveBackdropColor(
            appearance: appearance,
            colorSpace: colorSpace,
            dark: dark
        )
        snapshotCaptureCount += 1
        return true
    }

    func render(
        lensRectInPicker: CGRect,
        cornerRadius: CGFloat,
        lift: CGFloat,
        darkMode: Bool
    ) {
        guard let renderer,
            let metalLayer = layer as? CAMetalLayer,
            let snapshotTexture,
            bounds.width > 1,
            bounds.height > 1
        else { return }

        let scale = max(1, window?.backingScaleFactor ?? renderScale)
        renderScale = scale
        metalLayer.contentsScale = scale
        let drawableSize = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
        if metalLayer.drawableSize != drawableSize {
            metalLayer.drawableSize = drawableSize
        }

        let isFlipped = superview?.isFlipped ?? false
        let centerX = lensRectInPicker.midX - frame.minX
        let centerY = isFlipped ? (lensRectInPicker.midY - frame.minY) : (frame.maxY - lensRectInPicker.midY)
        let params = SettingsDraggableGlassOpticalParameters.parameters(
            for: lensRectInPicker.size,
            cornerRadius: cornerRadius,
            lift: lift
        )

        let uniforms = SettingsDraggableGlassLensRenderer.Uniforms(
            snapshotOrigin: SIMD2<Float>(Float(snapshotOriginTopDown.x), Float(snapshotOriginTopDown.y)),
            snapshotSize: SIMD2<Float>(Float(capturedSourceSize.width), Float(capturedSourceSize.height)),
            lensRect: SIMD4<Float>(
                Float(centerX),
                Float(centerY),
                Float(lensRectInPicker.width),
                Float(lensRectInPicker.height)
            ),
            backdropAndDark: SIMD4<Float>(
                backdropColor.x,
                backdropColor.y,
                backdropColor.z,
                darkMode ? 1 : 0
            ),
            opticsA: SIMD4<Float>(
                Float(scale),
                Float(params.radius),
                Float(params.depth),
                Float(params.bend)
            ),
            opticsB: SIMD4<Float>(
                Float(params.split),
                Float(params.zoom),
                Float(min(max(lift, 0), 1)),
                0
            )
        )
        renderer.render(into: metalLayer, snapshot: snapshotTexture, uniforms: uniforms)
    }

    func updateSnapshotOrigin(from sourceView: NSView) {
        let rect = sourceView.frame
        let isFlipped = superview?.isFlipped ?? false
        let originX = rect.minX - frame.minX
        let originY = isFlipped ? (rect.minY - frame.minY) : (frame.maxY - rect.maxY)
        snapshotOriginTopDown = CGPoint(x: originX, y: originY)
    }

    func clearSnapshot() {
        snapshotTexture = nil
        capturedSourceSize = .zero
        isHidden = true
    }

    private static func resolveBackdropColor(
        appearance: NSAppearance,
        colorSpace: CGColorSpace,
        dark: Bool
    ) -> SIMD3<Float> {
        var result = SIMD3<Float>(repeating: dark ? 0.145 : 0.968)
        guard let nsColorSpace = NSColorSpace(cgColorSpace: colorSpace) else { return result }
        appearance.performAsCurrentDrawingAppearance {
            guard let background = NSColor.windowBackgroundColor.usingColorSpace(nsColorSpace),
                let label = NSColor.labelColor.usingColorSpace(nsColorSpace)
            else { return }
            let overlayAlpha: CGFloat = dark ? 0.045 : 0.025
            let inverse = 1 - overlayAlpha
            result = SIMD3<Float>(
                Float(background.redComponent * inverse + label.redComponent * overlayAlpha),
                Float(background.greenComponent * inverse + label.greenComponent * overlayAlpha),
                Float(background.blueComponent * inverse + label.blueComponent * overlayAlpha)
            )
        }
        return result
    }
}
