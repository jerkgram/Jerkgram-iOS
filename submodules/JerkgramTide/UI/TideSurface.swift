import Foundation
import Metal
import QuartzCore

/// Pipeline compilation and drawable acquisition never block the UI. Allow
/// one outstanding command buffer. Coalesce waiting frames to the latest.
final class TideSurface: @unchecked Sendable {
    private final class Pipeline: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let state: MTLRenderPipelineState

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: TideLight.metal, options: nil) else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "tideVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "tideFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
            self.device = device
            self.queue = queue
            self.state = state
        }
    }

    // Give each encode its own pool. A worker can process multiple frames
    // before returning to the system, while the layer only has two drawables.
    private static let worker = DispatchQueue(label: "Jerkgram.Tide.Metal", qos: .userInitiated, autoreleaseFrequency: .workItem)
    // Compilation and cache invalidation are serialized on the encode worker.
    private final class PipelineCache: @unchecked Sendable {
        private var value: Pipeline?

        func get() -> Pipeline? {
            dispatchPrecondition(condition: .onQueue(TideSurface.worker))
            if let value { return value }
            let interval = TideProbe.begin("MetalPrepare")
            defer { TideProbe.end("MetalPrepare", interval) }
            value = Pipeline()
            return value
        }

        func discard(_ failed: Pipeline) {
            dispatchPrecondition(condition: .onQueue(TideSurface.worker))
            if value === failed { value = nil }
        }
    }
    private static let shared = PipelineCache()
    private let pipeline: Pipeline
    private struct Frame: Equatable {
        let input: TideFieldPose
        let size: CGSize
        let animated: Bool
    }
    private struct Request {
        let input: TideFieldPose
        let size: CGSize
        let scale: Double
        let animated: Bool
    }
    @MainActor private var last: Frame?
    @MainActor private var queued: Request?
    @MainActor private var resolution = TideResolution()
    @MainActor var onFailure: ((TideFieldFailure) -> Void)?
    @MainActor var onFirstFrame: (() -> Void)?
    @MainActor var onTier: (() -> Void)?
    @MainActor var fieldLimit: Int { resolution.fieldLimit }
    @MainActor var qualityTier: Int { resolution.tier }
    @MainActor var recoveryAllowed = true
    @MainActor var profileID = 0
    @MainActor private var flight = TideFieldFlight()
    @MainActor private var drawableRetries = 0
    private let slot = TideRenderSlot()
    let layer = CAMetalLayer()

    @MainActor private init(_ pipeline: Pipeline) {
        self.pipeline = pipeline
        layer.device = pipeline.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.allowsNextDrawableTimeout = true
        layer.isOpaque = true
        layer.opacity = 0
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    }

    @MainActor static func prepare(in slot: TideRenderSlot, _ done: @escaping @MainActor @Sendable (TideSurface?) -> Void) {
        slot.submit(on: worker) { ticket in
            let pipeline = shared.get()
            DispatchQueue.main.async {
                guard ticket.current else { return }
                done(pipeline.map { TideSurface($0) })
            }
        }
    }

    @MainActor func stop() {
        slot.cancel()
        queued = nil
        last = nil
        flight.end()
        onFailure = nil
        onFirstFrame = nil
        onTier = nil
        layer.removeAllAnimations()
        layer.isHidden = true
    }

    @MainActor func draw(_ input: TideFieldPose, size: CGSize, scale: Double, animated: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        // Preserve the last pose, including a final pause. Resolve density
        // only when submitting, after the previous GPU sample is known.
        if flight.pending {
            if animated && recoveryAllowed && flight.expired(at: CACurrentMediaTime()) {
                // Invalidate the old completion before its replacement can
                // attach. A timed-out Metal command itself cannot be cancelled.
                slot.cancel()
                TideProbe.event("MetalTimeout")
                fail(.timeout)
                return
            }
            if queued != nil { TideProbe.event("MetalCoalesced") }
            queued = Request(input: input, size: size, scale: scale, animated: animated)
            return
        }
        let frame = resolve(input, size: size, scale: scale, animated: animated)
        if last != frame { submit(frame) }
    }

    @MainActor private func resolve(_ input: TideFieldPose, size: CGSize, scale: Double, animated: Bool) -> Frame {
        let density = CGFloat(resolution.density(for: size, scale: scale))
        let pixels = CGSize(width: ceil(size.width * density), height: ceil(size.height * density))
        return Frame(input: input, size: pixels, animated: animated)
    }

    @MainActor private func fail(_ failure: TideFieldFailure) {
        flight.end()
        queued = nil
        if failure != .drawable {
            Self.worker.async { [pipeline = self.pipeline] in Self.shared.discard(pipeline) }
        }
        onFailure?(failure)
    }

    @MainActor private func submit(_ frame: Frame) {
        flight.begin(at: CACurrentMediaTime())
        if layer.drawableSize != frame.size { layer.drawableSize = frame.size }
        // A cancelled slot can sit in the serial queue until the next GPU
        // frame. Keep the layer with its weakly captured owner until then.
        slot.submit(on: Self.worker) { [weak self] ticket in
            guard let self, ticket.current else { return }
            let complete: @Sendable (TideFieldFailure, Double) -> Void = { [weak self] failure, seconds in
                DispatchQueue.main.async { [weak self] in
                    guard ticket.current, let self else { return }
                    TideProbe.gpu(seconds, pixels: frame.size, success: failure == .none, screen: self.profileID)
                    guard failure == .none else {
                        self.fail(failure)
                        return
                    }
                    self.flight.end()
                    self.drawableRetries = 0
                    let previous = self.resolution.tier
                    if frame.animated { self.resolution.record(seconds: seconds) }
                    self.last = frame
                    if self.layer.opacity == 0 {
                        CATransaction.begin()
                        CATransaction.setDisableActions(!frame.animated || !self.recoveryAllowed)
                        CATransaction.setAnimationDuration(0.35)
                        self.layer.opacity = 1
                        CATransaction.commit()
                        self.onFirstFrame?()
                    }
                    if previous != self.resolution.tier { self.onTier?() }
                    if let newest = self.queued {
                        self.queued = nil
                        self.draw(newest.input, size: newest.size, scale: newest.scale, animated: newest.animated)
                    }
                }
            }
            let interval = TideProbe.begin("Encode")
            defer { TideProbe.end("Encode", interval) }
            let acquire = TideProbe.begin("NextDrawable")
            let drawable = self.layer.nextDrawable()
            TideProbe.end("NextDrawable", acquire)
            guard let drawable else {
                // One short retry and one delayed recovery for a transiently
                // exhausted pool. The ticket also covers the wait while paused.
                DispatchQueue.main.async { [weak self] in
                    guard ticket.current, let self else { return }
                    guard self.recoveryAllowed, self.drawableRetries < 2 else { complete(.drawable, 0); return }
                    let delay = self.drawableRetries == 0 ? 0.1 : 0.5
                    self.drawableRetries += 1
                    let wait = TideProbe.begin("DrawableRetry")
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        TideProbe.end("DrawableRetry", wait)
                        guard ticket.current, let self else { return }
                        guard self.recoveryAllowed else { complete(.drawable, 0); return }
                        let retry = self.queued.map {
                            self.resolve($0.input, size: $0.size, scale: $0.scale, animated: $0.animated)
                        } ?? frame
                        self.queued = nil
                        self.submit(retry)
                    }
                }
                return
            }
            guard ticket.current else { return }
            guard let buffer = self.pipeline.queue.makeCommandBuffer() else { complete(.commandBuffer, 0); return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { complete(.encoder, 0); return }
            encoder.setRenderPipelineState(self.pipeline.state)
            frame.input.metalPacket.withUnsafeBytes { bytes in
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            guard ticket.current else { return }
            buffer.present(drawable)
            buffer.addCompletedHandler { result in
                complete(result.status == .completed ? .none : .completion, result.gpuEndTime - result.gpuStartTime)
            }
            buffer.commit()
        }
    }
}
