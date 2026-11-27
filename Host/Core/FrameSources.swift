//
//  FrameSources.swift
//  Viewfinder
//
//  What the virtual camera points at: a test pattern, a still image, a looping
//  video, or a camera connected to the Mac.
//

import AVFoundation
import AppKit
import CoreImage
import CoreText

protocol FrameSource: AnyObject {
    var name: String { get }
    func start()
    func stop()
    /// The picture to show now, upright. Called on the pipeline's queue.
    func currentImage(canvas: CGSize, frameNumber: Int) -> CIImage?
}

// MARK: - Test pattern

/// Colour bars, a running clock and orientation marks, so the picture shows at
/// a glance whether it is live, upright and mirrored.
final class TestPatternSource: FrameSource {
    let name = "Test pattern"
    private let start0 = Date()

    func start() {}
    func stop() {}

    func currentImage(canvas: CGSize, frameNumber: Int) -> CIImage? {
        let width = Int(canvas.width), height = Int(canvas.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        // Draw with the origin at the top left.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        let w = CGFloat(width), h = CGFloat(height), unit = min(w, h) / 100

        context.setFillColor(CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Colour bars across the top fifth.
        let bars: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0), (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75)]
        let barWidth = w / CGFloat(bars.count)
        for (index, bar) in bars.enumerated() {
            context.setFillColor(CGColor(srgbRed: bar.0, green: bar.1, blue: bar.2, alpha: 1))
            context.fill(CGRect(x: CGFloat(index) * barWidth, y: 0, width: barWidth + 1, height: h * 0.2))
        }

        // Grey ramp across the bottom.
        for step in 0..<8 {
            let grey = CGFloat(step) / 7
            context.setFillColor(CGColor(srgbRed: grey, green: grey, blue: grey, alpha: 1))
            context.fill(CGRect(x: CGFloat(step) * w / 8, y: h * 0.88, width: w / 8 + 1, height: h * 0.12))
        }

        // A hand sweeping once a second around the centre.
        let elapsed = Date().timeIntervalSince(start0)
        let center = CGPoint(x: w / 2, y: h * 0.52)
        let radius = min(w, h) * 0.3
        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        context.setLineWidth(unit * 0.6)
        context.strokeEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        let angle = elapsed.truncatingRemainder(dividingBy: 1) * 2 * .pi - .pi / 2
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.78, blue: 0.2, alpha: 1))
        context.setLineWidth(unit * 1.2)
        context.setLineCap(.round)
        context.move(to: center)
        context.addLine(to: CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
        context.strokePath()

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SS"
        drawText(formatter.string(from: Date()), in: context, size: unit * 9, weight: .bold, at: CGPoint(x: w / 2, y: center.y - unit * 3), color: .white)
        drawText("frame \(frameNumber)", in: context, size: unit * 4, weight: .medium, at: CGPoint(x: w / 2, y: center.y + unit * 7), color: NSColor(white: 1, alpha: 0.7))

        // Orientation and mirroring marks, inside the part a 16:9 preset keeps.
        drawText("▲ TOP", in: context, size: unit * 5, weight: .heavy, at: CGPoint(x: w / 2, y: h * 0.2 + unit * 7), color: NSColor(srgbRed: 1, green: 0.78, blue: 0.2, alpha: 1))
        drawText("L", in: context, size: unit * 10, weight: .heavy, at: CGPoint(x: w * 0.24, y: h * 0.52), color: NSColor(srgbRed: 0.35, green: 0.75, blue: 1, alpha: 1))
        drawText("R", in: context, size: unit * 10, weight: .heavy, at: CGPoint(x: w * 0.76, y: h * 0.52), color: NSColor(srgbRed: 1, green: 0.4, blue: 0.4, alpha: 1))
        drawText("VIEWFINDER TEST PATTERN · \(width)×\(height)", in: context, size: unit * 3, weight: .semibold, at: CGPoint(x: w / 2, y: h * 0.84), color: NSColor(white: 1, alpha: 0.6))

        guard let image = context.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    private func drawText(_ text: String, in context: CGContext, size: CGFloat, weight: NSFont.Weight, at center: CGPoint, color: NSColor) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(string)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.saveGState()
        // Text draws upward, so flip back locally.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: center.x - bounds.width / 2 - bounds.minX, y: center.y + bounds.height / 2 + bounds.minY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

// MARK: - Image

final class ImageSource: FrameSource {
    let url: URL
    private let image: CIImage?
    var name: String { url.lastPathComponent }

    init(url: URL) {
        self.url = url
        image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }

    var isValid: Bool { image != nil }

    func start() {}
    func stop() {}
    func currentImage(canvas: CGSize, frameNumber: Int) -> CIImage? { image }
}

// MARK: - Video

final class VideoSource: FrameSource {
    let url: URL
    private let player: AVPlayer
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ])
    private var orientation: CGImagePropertyOrientation = .up
    private var latest: CIImage?
    private var endObserver: NSObjectProtocol?
    var name: String { url.lastPathComponent }

    init(url: URL) {
        self.url = url
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        item.add(output)
        Task { [weak self] in
            guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                  let transform = try? await track.load(.preferredTransform) else { return }
            self?.orientation = Self.orientation(for: transform)
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            self?.player.seek(to: .zero)
            self?.player.play()
        }
    }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    var isPlaying: Bool { player.rate != 0 }
    func setPlaying(_ playing: Bool) { playing ? player.play() : player.pause() }

    func start() { player.play() }
    func stop() { player.pause() }

    func currentImage(canvas: CGSize, frameNumber: Int) -> CIImage? {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: time), let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            latest = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        }
        return latest
    }

    private static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a, t.b, t.c, t.d) {
        case (0, 1, -1, 0): .right
        case (0, -1, 1, 0): .left
        case (-1, 0, 0, -1): .down
        default: .up
        }
    }
}

// MARK: - Mac camera

final class CameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
    }

    static func availableDevices() -> [Device] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        if #available(macOS 13.0, *) { types.append(.deskViewCamera) }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    let deviceID: String
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.viewfinder.mac-camera")
    private let lock = NSLock()
    private var latest: CIImage?
    private(set) var name: String
    var onError: ((String) -> Void)?

    init(deviceID: String) {
        self.deviceID = deviceID
        name = AVCaptureDevice(uniqueID: deviceID)?.localizedName ?? "Camera"
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                granted ? self?.configureAndRun() : self?.onError?("Camera access was denied. Allow it in System Settings → Privacy & Security → Camera.")
            }
        default:
            onError?("Camera access is off. Allow it in System Settings → Privacy & Security → Camera.")
        }
    }

    private func configureAndRun() {
        queue.async { [self] in
            guard let device = AVCaptureDevice(uniqueID: deviceID), let input = try? AVCaptureDeviceInput(device: device) else {
                onError?("The camera \(name) is not available.")
                return
            }
            session.beginConfiguration()
            if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
            if session.canAddInput(input) { session.addInput(input) }
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            session.startRunning()
        }
    }

    func stop() {
        queue.async { [session] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        lock.lock()
        latest = image
        lock.unlock()
    }

    func currentImage(canvas: CGSize, frameNumber: Int) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }
}
