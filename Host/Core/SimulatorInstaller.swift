//
//  SimulatorInstaller.swift
//  Viewfinder
//
//  Loads the virtual camera into every app a simulator launches, by adding it
//  to DYLD_INSERT_LIBRARIES in that simulator's launchd. It lasts until the
//  simulator shuts down; apps already running need a relaunch to pick it up.
//

import Foundation

struct SimulatorDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let runtime: String
}

enum SimulatorInstaller {
    static let libraryName = "ViewfinderSimCamera.dylib"

    /// A path that stays put across app updates, so installed simulators keep working.
    static var installedLibraryURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Viewfinder", isDirectory: true).appendingPathComponent(libraryName)
    }

    /// The library shipped with this build: in the app's resources, or next to the CLI.
    static var bundledLibraryURL: URL? {
        if let url = Bundle.main.url(forResource: "ViewfinderSimCamera", withExtension: "dylib") { return url }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let sibling = executable.deletingLastPathComponent().appendingPathComponent(libraryName)
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    /// Copies the bundled library to its stable path if it differs. Replaced by
    /// rename, so apps that have the old one loaded are not disturbed.
    @discardableResult
    static func refreshInstalledLibrary() throws -> URL {
        let destination = installedLibraryURL
        guard let source = bundledLibraryURL else {
            if FileManager.default.fileExists(atPath: destination.path) { return destination }
            throw NSError(domain: "Viewfinder", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(libraryName) is missing from this build."])
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let a = try? Data(contentsOf: source), let b = try? Data(contentsOf: destination), a == b { return destination }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).dylib")
        try fm.copyItem(at: source, to: temporary)
        _ = try fm.replaceItemAt(destination, withItemAt: temporary)
        return destination
    }

    // MARK: Simulators

    static func bootedDevices() -> [SimulatorDevice] {
        guard let output = run(["simctl", "list", "devices", "booted", "-j"]),
              let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let runtimes = json["devices"] as? [String: [[String: Any]]] else { return [] }
        var devices: [SimulatorDevice] = []
        for (runtime, list) in runtimes {
            // "com.apple.CoreSimulator.SimRuntime.iOS-27-0" → "iOS 27.0"
            let parts = (runtime.components(separatedBy: ".").last ?? runtime).split(separator: "-")
            let runtimeName = parts.count > 1 ? "\(parts[0]) \(parts.dropFirst().joined(separator: "."))" : String(parts.first ?? "")
            for device in list where (device["state"] as? String) == "Booted" {
                guard let udid = device["udid"] as? String, let name = device["name"] as? String else { continue }
                devices.append(SimulatorDevice(id: udid, name: name, runtime: runtimeName))
            }
        }
        return devices.sorted { $0.name < $1.name }
    }

    static func isInstalled(in udid: String) -> Bool {
        currentInsertList(udid).contains(installedLibraryURL.path)
    }

    static func install(in udid: String) throws {
        let path = try refreshInstalledLibrary().path
        var list = currentInsertList(udid)
        guard !list.contains(path) else { return }
        list.append(path)
        guard run(["simctl", "spawn", udid, "launchctl", "setenv", "DYLD_INSERT_LIBRARIES", list.joined(separator: ":")]) != nil else {
            throw NSError(domain: "Viewfinder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not set DYLD_INSERT_LIBRARIES in simulator \(udid)."])
        }
    }

    static func uninstall(from udid: String) {
        let list = currentInsertList(udid).filter { !$0.hasSuffix("/\(libraryName)") }
        if list.isEmpty {
            run(["simctl", "spawn", udid, "launchctl", "unsetenv", "DYLD_INSERT_LIBRARIES"])
        } else {
            run(["simctl", "spawn", udid, "launchctl", "setenv", "DYLD_INSERT_LIBRARIES", list.joined(separator: ":")])
        }
    }

    private static func currentInsertList(_ udid: String) -> [String] {
        let value = run(["simctl", "spawn", udid, "launchctl", "getenv", "DYLD_INSERT_LIBRARIES"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }

    @discardableResult
    private static func run(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // CoreSimulator can stall while a simulator boots or shuts down; never wait on it for long.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
