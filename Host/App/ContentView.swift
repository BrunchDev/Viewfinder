//
//  ContentView.swift
//  Viewfinder
//

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(FeedModel.self) private var model
    @State private var isDropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            preview
            Divider()
            Inspector()
                .frame(width: 300)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { model.open(url) }
            }
            return true
        }
    }

    private var preview: some View {
        ZStack(alignment: .bottom) {
            Color.black
            LayerView(layer: model.previewLayer)
                .padding(16)
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(8)
                    .overlay(Text("Drop an image or video").font(.title3.weight(.semibold)).foregroundStyle(.white))
            }
            StatusBar()
                .padding(12)
        }
    }

    static func presentOpenPanel(model: FeedModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie, .video]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.open(url) }
    }
}

// MARK: - Status

private struct StatusBar: View {
    @Environment(FeedModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            Label("\(model.framesPerSecond) fps", systemImage: "dot.radiowaves.left.and.right")
                .foregroundStyle(model.framesPerSecond > 0 ? .green : .secondary)
            Divider().frame(height: 14)
            if let client = model.connectedClient {
                Label(client, systemImage: "iphone")
            } else {
                Label("No app reading the camera", systemImage: "iphone.slash")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout.monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
    }
}

// MARK: - Inspector

private struct Inspector: View {
    @Environment(FeedModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            if let error = model.startupError {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            }
            if model.lostOwnership {
                Section {
                    Text("Another Viewfinder (the app or the viewfinder command) took over the feed.")
                    Button("Take Over Again") { model.takeOverFeed() }
                }
            }

            Section("Source") {
                Picker("Source", selection: $model.sourceKind) {
                    ForEach(SourceKind.allCases) { kind in
                        Label(kind.label, systemImage: kind.symbol).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                sourceDetail

                if let error = model.sourceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            }

            Section("Picture") {
                Picker("Shape", selection: $model.settings.aspect) {
                    ForEach(CanvasAspect.allCases) { Text($0.label).tag($0) }
                }
                Picker("Size", selection: $model.settings.longSide) {
                    ForEach(OutputSettings.longSideChoices, id: \.self) { side in
                        let size = OutputSettings(aspect: model.settings.aspect, longSide: side).canvasSize
                        Text("\(Int(size.width)) × \(Int(size.height))").tag(side)
                    }
                }
                Picker("Frame rate", selection: $model.settings.framesPerSecond) {
                    ForEach(OutputSettings.frameRateChoices, id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Scaling", selection: $model.settings.fill) {
                    Text("Fill").tag(true)
                    Text("Fit").tag(false)
                }
                .pickerStyle(.segmented)
                Toggle("Mirror", isOn: $model.settings.mirror)
            }

            Section {
                ForEach(model.simulators) { status in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status.device.name)
                            Text(status.device.runtime).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if status.installed {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                .help("Apps launched in this simulator see the virtual camera.")
                            Button("Remove") { model.uninstall(status.device) }
                                .buttonStyle(.borderless)
                        } else {
                            Button("Install") { model.install(status.device) }
                        }
                    }
                }
                if model.simulators.isEmpty {
                    Text("No simulator is running.").foregroundStyle(.secondary)
                }
                Toggle("Install in every booted simulator", isOn: $model.autoInstall)
                if let error = model.installError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Simulators")
            } footer: {
                Text("Apps see a Back and a Front Camera through AVFoundation. Relaunch an app that was already running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var sourceDetail: some View {
        @Bindable var model = model
        switch model.sourceKind {
        case .pattern:
            Text("Colour bars, a running clock and L/R and TOP marks, to check the picture is live, upright and not mirrored.")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .image:
            fileRow(url: model.imageURL, placeholder: "No image chosen")
        case .video:
            fileRow(url: model.videoURL, placeholder: "No video chosen")
            if model.videoURL != nil {
                Button(model.isVideoPlaying ? "Pause" : "Play", systemImage: model.isVideoPlaying ? "pause.fill" : "play.fill") {
                    model.setVideoPlaying(!model.isVideoPlaying)
                }
            }
        case .camera:
            if model.cameras.isEmpty {
                Text("No camera found on this Mac.").foregroundStyle(.secondary)
            } else {
                Picker("Camera", selection: Binding(get: { model.cameraID ?? "" }, set: { model.cameraID = $0; model.applySource() })) {
                    ForEach(model.cameras) { Text($0.name).tag($0.id) }
                }
            }
            Button("Refresh Cameras") { model.refreshCameras() }
                .buttonStyle(.borderless)
        }
    }

    private func fileRow(url: URL?, placeholder: String) -> some View {
        HStack {
            Text(url?.lastPathComponent ?? placeholder)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(url == nil ? .secondary : .primary)
            Spacer()
            Button("Choose…") { ContentView.presentOpenPanel(model: model) }
        }
    }
}

// MARK: - Layer host

private struct LayerView: NSViewRepresentable {
    let layer: CALayer

    func makeNSView(context: Context) -> LayerHostView { LayerHostView(content: layer) }
    func updateNSView(_ nsView: LayerHostView, context: Context) {}
}

/// Keeps the preview layer the size of the view.
final class LayerHostView: NSView {
    private let content: CALayer

    init(content: CALayer) {
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        CATransaction.commit()
    }
}
