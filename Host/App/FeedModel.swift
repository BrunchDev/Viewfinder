//
//  FeedModel.swift
//  Viewfinder
//

import AppKit
import CoreVideo
import Foundation
import Observation
import QuartzCore

enum SourceKind: String, CaseIterable, Identifiable {
    case pattern, image, video, camera
    var id: String { rawValue }
    var label: String {
        switch self {
        case .pattern: "Pattern"
        case .image: "Image"
        case .video: "Video"
        case .camera: "Camera"
        }
    }
    var symbol: String {
        switch self {
        case .pattern: "square.grid.3x3.topleft.filled"
        case .image: "photo"
        case .video: "film"
        case .camera: "web.camera"
        }
    }
}

struct SimulatorStatus: Identifiable, Hashable {
    let device: SimulatorDevice
    let installed: Bool
    var id: String { device.id }
}

@MainActor @Observable
final class FeedModel {
    // MARK: Source
    var sourceKind: SourceKind = .pattern { didSet { if oldValue != sourceKind { applySource() } } }
    var imageURL: URL? { didSet { UserDefaults.standard.set(imageURL?.path, forKey: "imagePath") } }
    var videoURL: URL? { didSet { UserDefaults.standard.set(videoURL?.path, forKey: "videoPath") } }
    var cameraID: String? { didSet { UserDefaults.standard.set(cameraID, forKey: "cameraID") } }
    var cameras: [CameraSource.Device] = []
    var isVideoPlaying = true
    var sourceError: String?

    // MARK: Output
    var settings: OutputSettings { didSet { settings.save(); pipeline?.settings = settings } }

    // MARK: Status
    var framesPerSecond = 0
    var connectedClient: String?
    var lostOwnership = false
    var startupError: String?

    // MARK: Simulator list
    var simulators: [SimulatorStatus] = []
    /// Off by default: other people's (or other agents') simulators run on the same Mac.
    var autoInstall: Bool { didSet { UserDefaults.standard.set(autoInstall, forKey: "autoInstall") } }
    var installError: String?

    /// Shows each published frame.
    let previewLayer = CALayer()

    private var pipeline: FeedPipeline?
    private var currentSource: FrameSource?
    private var statusTimer: Timer?
    private var simulatorTask: Task<Void, Never>?
    private var isRefreshingSimulators = false

    init() {
        settings = OutputSettings.load()
        autoInstall = UserDefaults.standard.object(forKey: "autoInstall") as? Bool ?? false
        if let path = UserDefaults.standard.string(forKey: "imagePath") { imageURL = URL(fileURLWithPath: path) }
        if let path = UserDefaults.standard.string(forKey: "videoPath") { videoURL = URL(fileURLWithPath: path) }
        cameraID = UserDefaults.standard.string(forKey: "cameraID")
        if let kind = UserDefaults.standard.string(forKey: "sourceKind").flatMap(SourceKind.init(rawValue:)) { sourceKind = kind }

        previewLayer.contentsGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor

        do {
            let pipeline = try FeedPipeline(settings: settings)
            let layer = previewLayer
            var previewCounter = 0
            pipeline.onFrame = { buffer in
                // Every other frame is plenty for the preview.
                previewCounter += 1
                guard previewCounter % 2 == 0, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
                DispatchQueue.main.async {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.contents = surface
                    CATransaction.commit()
                }
            }
            pipeline.onLostOwnership = { [weak self] in
                DispatchQueue.main.async { self?.lostOwnership = true }
            }
            self.pipeline = pipeline
        } catch {
            startupError = String(describing: error)
        }

        refreshCameras()
        applySource()
        pipeline?.start()
        startStatusUpdates()
        startSimulatorWatch()
    }

    // MARK: Sources

    /// What the camera is showing, for the menu bar.
    var sourceTitle: String {
        switch sourceKind {
        case .pattern: "Test pattern"
        case .image: imageURL?.lastPathComponent ?? "No image chosen"
        case .video: videoURL?.lastPathComponent ?? "No video chosen"
        case .camera: cameras.first { $0.id == cameraID }?.name ?? "No camera"
        }
    }

    func refreshCameras() {
        cameras = CameraSource.availableDevices()
        if cameraID == nil || !cameras.contains(where: { $0.id == cameraID }) { cameraID = cameras.first?.id }
    }

    func applySource() {
        UserDefaults.standard.set(sourceKind.rawValue, forKey: "sourceKind")
        sourceError = nil
        let source: FrameSource?
        switch sourceKind {
        case .pattern:
            source = TestPatternSource()
        case .image:
            if let imageURL {
                let image = ImageSource(url: imageURL)
                if image.isValid { source = image } else { source = nil; sourceError = "Could not read \(imageURL.lastPathComponent)." }
            } else { source = nil }
        case .video:
            if let videoURL {
                source = VideoSource(url: videoURL)
                isVideoPlaying = true
            } else { source = nil }
        case .camera:
            if let cameraID {
                let camera = CameraSource(deviceID: cameraID)
                camera.onError = { [weak self] message in DispatchQueue.main.async { self?.sourceError = message } }
                source = camera
            } else { source = nil }
        }
        currentSource = source
        pipeline?.source = source
    }

    func open(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ["mov", "mp4", "m4v", "avi", "mkv", "hevc"].contains(ext) {
            videoURL = url
            sourceKind == .video ? applySource() : (sourceKind = .video)
        } else {
            imageURL = url
            sourceKind == .image ? applySource() : (sourceKind = .image)
        }
    }

    func setVideoPlaying(_ playing: Bool) {
        (currentSource as? VideoSource)?.setPlaying(playing)
        isVideoPlaying = playing
    }

    func takeOverFeed() {
        lostOwnership = false
        pipeline?.reclaim()
    }

    // MARK: Status

    private func startStatusUpdates() {
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pipeline = self.pipeline else { return }
                self.framesPerSecond = pipeline.framesPerSecond
                self.connectedClient = pipeline.connectedClient
            }
        }
    }

    // MARK: Simulators

    private func startSimulatorWatch() {
        simulatorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshSimulators()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    /// Lists the booted simulators every few seconds, which is cheap. Each one
    /// is asked whether the camera is installed only when it first appears or
    /// after Install/Remove, since that means running a command inside it.
    func refreshSimulators(force: Bool = false) async {
        guard !isRefreshingSimulators else { return }
        isRefreshingSimulators = true
        defer { isRefreshingSimulators = false }

        let autoInstall = self.autoInstall
        let known = force ? [:] : Dictionary(uniqueKeysWithValues: simulators.map { ($0.id, $0.installed) })
        let result: (statuses: [SimulatorStatus], error: String?) = await Task.detached {
            var error: String?
            var statuses: [SimulatorStatus] = []
            for device in SimulatorInstaller.bootedDevices() {
                var installed = known[device.id] ?? SimulatorInstaller.isInstalled(in: device.id)
                if !installed && autoInstall {
                    do {
                        try SimulatorInstaller.install(in: device.id)
                        installed = true
                    } catch let failure {
                        error = failure.localizedDescription
                    }
                }
                statuses.append(SimulatorStatus(device: device, installed: installed))
            }
            return (statuses, error)
        }.value
        simulators = result.statuses
        installError = result.error
    }

    func install(_ device: SimulatorDevice) {
        Task {
            await Task.detached { try? SimulatorInstaller.install(in: device.id) }.value
            await refreshSimulators(force: true)
        }
    }

    func uninstall(_ device: SimulatorDevice) {
        autoInstall = false
        Task {
            await Task.detached { SimulatorInstaller.uninstall(from: device.id) }.value
            await refreshSimulators(force: true)
        }
    }
}
