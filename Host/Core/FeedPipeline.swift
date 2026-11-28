//
//  FeedPipeline.swift
//  Viewfinder
//
//  Pulls a picture from the current source at the chosen frame rate, fits it
//  to the canvas and publishes it.
//

import CoreImage
import CoreVideo
import Foundation

final class FeedPipeline {
    private let publisher: FeedPublisher
    private let queue = DispatchQueue(label: "com.viewfinder.pipeline", qos: .userInteractive)
    private let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero
    private var frameNumber = 0
    private var framesThisSecond = 0
    private var secondStart = Date()

    private let lock = NSLock()
    private var _source: FrameSource?
    private var _settings: OutputSettings

    /// Each published frame, for a preview. Called on the pipeline's queue.
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Frames published in the last second.
    private(set) var framesPerSecond: Int = 0
    /// Called once when another Viewfinder takes over the feed.
    var onLostOwnership: (() -> Void)?

    init(settings: OutputSettings) throws {
        publisher = try FeedPublisher()
        _settings = settings
    }

    var source: FrameSource? {
        get { lock.withLock { _source } }
        set {
            let old = lock.withLock { () -> FrameSource? in
                let old = _source
                _source = newValue
                return old
            }
            if old !== newValue {
                old?.stop()
                newValue?.start()
            }
            publisher.setSourceName(newValue?.name ?? "")
        }
    }

    var settings: OutputSettings {
        get { lock.withLock { _settings } }
        set {
            let rateChanged = lock.withLock { () -> Bool in
                let changed = _settings.framesPerSecond != newValue.framesPerSecond
                _settings = newValue
                return changed
            }
            if rateChanged, timer != nil { start() }
        }
    }

    var connectedClient: String? { publisher.connectedClient }
    var isOwner: Bool { publisher.isOwner }

    func setRemovedSimulators(_ udids: [String]) { publisher.setRemovedSimulators(udids) }

    func reclaim() {
        publisher.reclaim()
        start()
    }

    func start() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = 1.0 / Double(max(settings.framesPerSecond, 1))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        source?.stop()
    }

    private func tick() {
        guard publisher.isOwner else {
            timer?.cancel()
            timer = nil
            onLostOwnership?()
            return
        }
        let settings = self.settings
        let canvas = settings.canvasSize
        frameNumber += 1
        let image = source?.currentImage(canvas: canvas, frameNumber: frameNumber)
        guard let buffer = render(image, settings: settings) else {
            publisher.heartbeat()
            return
        }
        publisher.publish(buffer)
        onFrame?(buffer)

        framesThisSecond += 1
        if Date().timeIntervalSince(secondStart) >= 1 {
            framesPerSecond = framesThisSecond
            framesThisSecond = 0
            secondStart = Date()
        }
    }

    // MARK: Compositing

    private func render(_ image: CIImage?, settings: OutputSettings) -> CVPixelBuffer? {
        let size = settings.canvasSize
        guard let buffer = makeBuffer(size: size) else { return nil }

        var output = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        if let image, image.extent.width > 0, image.extent.height > 0 {
            let extent = image.extent
            let sx = size.width / extent.width, sy = size.height / extent.height
            let scale = settings.fill ? max(sx, sy) : min(sx, sy)
            var placed = image
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            placed = placed.transformed(by: CGAffineTransform(translationX: (size.width - extent.width * scale) / 2, y: (size.height - extent.height * scale) / 2))
            if settings.mirror {
                placed = placed.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: size.width, ty: 0))
            }
            output = placed.composited(over: output).cropped(to: CGRect(origin: .zero, size: size))
        }
        context.render(output, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return buffer
    }

    private func makeBuffer(size: CGSize) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = size
        }
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        return buffer
    }
}
