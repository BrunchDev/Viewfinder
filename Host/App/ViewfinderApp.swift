//
//  ViewfinderApp.swift
//  Viewfinder
//
//  A menu-bar app: no Dock icon and no window at launch. The menu-bar icon
//  switches sources and installs the camera into simulators; the window, for
//  the preview and picture settings, opens from there.
//

import SwiftUI

@main
struct ViewfinderApp: App {
    @State private var model = FeedModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarMenu()
                .environment(model)
        } label: {
            Image("MenuBarIcon")
                .accessibilityLabel("Viewfinder")
        }

        Window("Viewfinder", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 760, minHeight: 560)
        }
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Image or Video…") { ContentView.presentOpenPanel(model: model) }
                    .keyboardShortcut("o")
            }
        }
    }
}

/// The feed's state, the source picker and the simulators, without opening the window.
private struct MenuBarMenu: View {
    @Environment(FeedModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Text("\(model.sourceTitle) · \(model.framesPerSecond) fps")
        Text(model.connectedClient.map { "Camera in use by \($0)" } ?? "No app is using the camera")
        if model.lostOwnership {
            Button("Take Over the Feed Again") { model.takeOverFeed() }
        }

        Divider()
        Picker("Source", selection: $model.sourceKind) {
            ForEach(SourceKind.allCases) { kind in
                Label(kind.label, systemImage: kind.symbol).tag(kind)
            }
        }
        .pickerStyle(.inline)
        Button("Open Image or Video…") {
            NSApp.activate()
            ContentView.presentOpenPanel(model: model)
        }
        .keyboardShortcut("o")

        Divider()
        Section("Simulators") {
            if model.simulators.isEmpty {
                Text("No simulator is running")
            }
            ForEach(model.simulators) { status in
                Toggle(status.device.name, isOn: Binding(
                    get: { status.installed },
                    set: { $0 ? model.install(status.device) : model.uninstall(status.device) }
                ))
            }
        }

        Divider()
        Button("Show Window…") {
            openWindow(id: "main")
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Button("Quit Viewfinder") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
