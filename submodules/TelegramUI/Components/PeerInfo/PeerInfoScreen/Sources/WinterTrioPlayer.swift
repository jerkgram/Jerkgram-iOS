import Foundation
import UIKit
import Darwin
import CryptoKit
import AppBundle
import ComponentFlow
import SwiftSignalKit
import GZip
import LottieComponent
import LottieBinding
import Display

func trioNow() -> Double {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1e9
}

private final class TrioContent: LottieComponent.Content {
    private static let reader = DispatchQueue(label: "Jerkgram.Trio.TGS", qos: .userInitiated)
    let clip: TrioClip
    var error: ((Bool) -> Void)?
    var canDecode: (() -> Bool)?
    private var work: DispatchWorkItem?

    init(_ clip: TrioClip) {
        self.clip = clip
        super.init()
    }

    override var usesAuthoredTiming: Bool { ExclusiveArt.decodedSHA256[clip.name] != nil }
    override var frameRange: Range<Double> { 0.0 ..< 1.0 }
    override func isEqual(to other: LottieComponent.Content) -> Bool { self === other }

    func cancel() {
        work?.cancel()
        work = nil
        error = nil
        canDecode = nil
    }

    static func validated(_ clip: TrioClip) -> Data? {
        return autoreleasepool {
            guard let url = getAppBundle().url(forResource: clip.name, withExtension: "tgs"),
                  let gz = try? Data(contentsOf: url), gz.count < 1024 * 1024,
                  SHA256.hash(data: gz).map({ String(format: "%02x", $0) }).joined() == clip.digest,
                  let json = TGGUnzipData(gz, 5 * 1024 * 1024),
                  ExclusiveArt.decodedSHA256[clip.name].map({ expected in
                      SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined() == expected
                  }) ?? true,
                  let meta = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                  meta["w"] as? Int == 512, meta["h"] as? Int == 512,
                  meta["fr"] as? Int == 60, meta["ip"] as? Int == 0,
                  meta["op"] as? Int == clip.frames else { return nil }
            return json
        }
    }

    override func load(_ f: @escaping (LottieComponent.ContentData) -> Void) -> Disposable {
        let clip = self.clip
        let job = DispatchWorkItem { [weak self] in
            let raw = TrioContent.validated(clip)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.work != nil else { return }
                if let raw, self.canDecode?() == true { f(.animation(data: raw)) } else { self.error?(raw == nil) }
            }
        }
        work = job
        Self.reader.async(execute: job)
        return ActionDisposable { job.cancel() }
    }
}

// Only preparation runs on the background queue. Once published, each
// decoder belongs to this profile's main-thread scrubbing session.
final class TrioPhotoRenderer {
    private static let queue = DispatchQueue(label: "Jerkgram.Trio.Photo", qos: .userInitiated)
    private var pair: (LottieInstance, LottieInstance)?
    private var work: DispatchWorkItem?
    private var last: TrioPhotoCursor.Sample?
    private var image: UIImage?

    init(art: TrioArt, ready: @escaping () -> Void) {
        let job = DispatchWorkItem { [weak self] in
            guard self != nil else { return }
            func decode(_ clip: TrioClip) -> LottieInstance? {
                guard let data = TrioContent.validated(clip),
                      let instance = makeLottieInstance(data: data, fitzModifier: .none, colorReplacements: nil),
                      instance.frameCount == Int32(clip.frames) else { return nil }
                return instance
            }
            let hide = decode(art.hide)
            guard self != nil else { return }
            let restore = decode(art.restore)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.work = nil
                guard let hide, let restore else {
                    return
                }
                self.pair = (hide, restore)
                ready()
            }
        }
        work = job
        Self.queue.async(execute: job)
    }

    deinit { work?.cancel() }

    func frame(_ sample: TrioPhotoCursor.Sample) -> UIImage? {
        if sample == last { return image }
        guard let pair else { return nil }
        let instance = sample.restore ? pair.1 : pair.0
        guard let context = DrawingContext(size: CGSize(width: 512, height: 512), scale: 1, opaque: false, clear: true) else { return nil }
        instance.renderFrame(with: Int32(sample.index), into: context.bytes.assumingMemoryBound(to: UInt8.self),
                             width: 512, height: 512, bytesPerRow: Int32(context.bytesPerRow))
        guard let rendered = context.generateImage() else { return nil }
        last = sample
        image = rendered
        return rendered
    }
}

// One fresh native view per request. Object identity is the play token.
final class TrioPlayer {

    enum Outcome { case completed(UIImage), failed, invalid, cancelled }
    private let component = ComponentView<Empty>()
    private let content: TrioContent
    private let deadline = trioNow() + 2.0
    private var timeout: DispatchWorkItem?
    private var lastIndex = -1
    private var started = false
    var repeatCycle: (() -> Bool)?
    private var completion: ((Outcome) -> Void)?
    private var view: LottieComponent.View? { component.view as? LottieComponent.View }

    init(_ clip: TrioClip) { content = TrioContent(clip) }

    func mount(in host: UIView, allowed: @escaping () -> Bool, onStart: @escaping () -> Void, completion: @escaping (Outcome) -> Void) {
        self.completion = completion
        content.canDecode = { [weak self] in
            guard let self else { return false }
            return self.completion != nil && allowed() && trioNow() < self.deadline
        }
        content.error = { [weak self] invalid in

            self?.finish(invalid ? .invalid : .failed)
        }
        let size = CGSize(width: 512, height: 512)
        let _ = component.update(transition: .immediate, component: AnyComponent(LottieComponent(
            content: content, startingPosition: .begin, size: size, renderingScale: 1, loop: false
        )), environment: {}, containerSize: size)
        guard let view else { finish(.failed); return }
        view.isUserInteractionEnabled = false
        view.externalShouldPlay = false
        view.frame = host.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.alpha = 0
        host.addSubview(view)
        arm(until: deadline)
        view.onFrameUpdate = { [weak self, weak view] index in
            guard let self else { return }
            self.lastIndex = index
            guard index == 0, !self.started else { return }
            // LottieComponent sends the index BEFORE rendering into its image.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, self.completion != nil, !self.started, let view else { return }
                guard allowed(), view.window != nil, trioNow() < self.deadline, self.lastIndex == 0,
                      let image = view.image, image.cgImage?.width == 512, image.cgImage?.height == 512 else {

                    self.finish(.failed)
                    return
                }
                if self.content.clip.frames == 1 {
                    self.finish(.completed(image))
                    return
                }
                self.started = true
                view.externalShouldPlay = true
                // The validated frame and window may precede HierarchyTrackingLayer.
                // A deferred playOnce loses its completion on hierarchy entry.
                // The owner already gates focus, scene, motion and cancellation.
                self.runCycle(allowed)
                guard self.completion != nil else { return }
                view.alpha = 1
                onStart()
            }
        }
    }

    private func runCycle(_ allowed: @escaping () -> Bool) {
        guard let view else { finish(.failed); return }
        view.playOnce(force: true, completion: { [weak self, weak view] in
            guard let self, self.completion != nil else { return }
            guard self.lastIndex == self.content.clip.frames - 1, let image = view?.image, allowed() else {

                self.finish(.failed)
                return
            }
            if self.repeatCycle?() == true {
                self.runCycle(allowed)
            } else {
                self.finish(.completed(image))
            }
        })
        guard view.isPlaying else { finish(.failed); return }
        arm(until: trioNow() + Double(content.clip.frames) / 60 * 2 + 0.5)
    }

    private func arm(until time: Double) {
        timeout?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if trioNow() < time { self.arm(until: time) } else {

                self.finish(.failed)
            }
        }
        timeout = task
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - trioNow()), execute: task)
    }

    func cancel() { finish(.cancelled) }

    private func finish(_ result: Outcome) {
        guard let callback = completion else { return }
        completion = nil
        timeout?.cancel()
        timeout = nil
        content.cancel()
        view?.onFrameUpdate = { _ in }
        view?.output = nil
        view?.stop(at: nil)
        view?.removeFromSuperview()
        callback(result)
    }

    deinit { cancel() }
}
