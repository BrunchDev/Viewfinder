//
//  main.swift
//  viewfinder — the command-line feed, for scripts, CI and agents.
//

import AVFoundation
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: viewfinder <command> [options]

Feed commands (run until Ctrl-C):
  pattern                 Test pattern with a running clock and orientation marks
  image <file>            A still image
  video <file>            A video, looping
  camera [name|index]     A camera on this Mac (default: the first)

Other commands:
  cameras                 List the Mac's cameras
  install [udid…]         Load the virtual camera into booted simulators (all, or the ones named)
  uninstall [udid…]       Remove it again
  status                  Show which booted simulators have it

Options for feed commands:
  --aspect 3:4|9:16|1:1|4:3|16:9   Shape of the picture (default 3:4, an iPhone sensor held upright)
  --size <pixels>                  Longer side (default 1920)
  --fps <n>                        Frame rate (default 30)
  --fit                            Letterbox instead of filling
  --mirror                         Mirror the picture
  --install                        Also install into every booted simulator first
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("viewfinder: \(message)\n".utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { print(usage); exit(0) }
arguments.removeFirst()

var settings = OutputSettings()
var shouldInstall = false
var positional: [String] = []
var index = 0
while index < arguments.count {
    let argument = arguments[index]
    func value() -> String {
        index += 1
        guard index < arguments.count else { fail("\(argument) needs a value") }
        return arguments[index]
    }
    switch argument {
    case "--aspect": settings.aspect = CanvasAspect(rawValue: value()) ?? { fail("unknown aspect") }()
    case "--size": settings.longSide = Int(value()) ?? { fail("--size needs a number") }()
    case "--fps": settings.framesPerSecond = Int(value()) ?? { fail("--fps needs a number") }()
    case "--fit": settings.fill = false
    case "--mirror": settings.mirror = true
    case "--install": shouldInstall = true
    case "-h", "--help": print(usage); exit(0)
    default: positional.append(argument)
    }
    index += 1
}

func installAll(_ udids: [String]) {
    let devices = SimulatorInstaller.bootedDevices().filter { udids.isEmpty || udids.contains($0.id) }
    if devices.isEmpty { print("No booted simulator\(udids.isEmpty ? "" : " matches").") }
    for device in devices {
        do {
            try SimulatorInstaller.install(in: device.id)
            print("Installed in \(device.name) (\(device.runtime)). Relaunch apps that were already running.")
        } catch {
            print("Could not install in \(device.name): \(error.localizedDescription)")
        }
    }
}

switch command {
case "cameras":
    for (number, device) in CameraSource.availableDevices().enumerated() { print("\(number)  \(device.name)  [\(device.id)]") }
    exit(0)
case "install":
    installAll(positional)
    exit(0)
case "uninstall":
    for device in SimulatorInstaller.bootedDevices() where positional.isEmpty || positional.contains(device.id) {
        SimulatorInstaller.uninstall(from: device.id)
        print("Removed from \(device.name).")
    }
    exit(0)
case "status":
    for device in SimulatorInstaller.bootedDevices() {
        print("\(SimulatorInstaller.isInstalled(in: device.id) ? "✓" : "–")  \(device.name) (\(device.runtime))  \(device.id)")
    }
    exit(0)
case "pattern", "image", "video", "camera":
    break
case "-h", "--help", "help":
    print(usage)
    exit(0)
default:
    fail("unknown command \(command)\n\n\(usage)")
}

let source: FrameSource
switch command {
case "pattern":
    source = TestPatternSource()
case "image":
    guard let path = positional.first else { fail("image needs a file") }
    let image = ImageSource(url: URL(fileURLWithPath: path))
    guard image.isValid else { fail("could not read \(path)") }
    source = image
case "video":
    guard let path = positional.first else { fail("video needs a file") }
    guard FileManager.default.fileExists(atPath: path) else { fail("no such file \(path)") }
    source = VideoSource(url: URL(fileURLWithPath: path))
default:
    let devices = CameraSource.availableDevices()
    let wanted = positional.first
    let device = wanted.flatMap { name in Int(name).flatMap { devices.indices.contains($0) ? devices[$0] : nil } ?? devices.first { $0.name.localizedCaseInsensitiveContains(name) || $0.id == name } } ?? (wanted == nil ? devices.first : nil)
    guard let device else { fail("no camera\(wanted.map { " matching \($0)" } ?? "") — see `viewfinder cameras`") }
    let camera = CameraSource(deviceID: device.id)
    camera.onError = { fail($0) }
    source = camera
}

if shouldInstall { installAll([]) }

let pipeline: FeedPipeline
do { pipeline = try FeedPipeline(settings: settings) } catch { fail(String(describing: error)) }
pipeline.onLostOwnership = { fail("another Viewfinder took over the feed") }
pipeline.source = source
pipeline.start()

let size = settings.canvasSize
print("Publishing \(source.name) at \(Int(size.width))×\(Int(size.height)), \(settings.framesPerSecond) fps. Ctrl-C to stop.")

for signal in [SIGINT, SIGTERM] {
    Foundation.signal(signal, SIG_IGN)
    let handler = DispatchSource.makeSignalSource(signal: signal, queue: .main)
    handler.setEventHandler {
        pipeline.stop()
        print("\nStopped.")
        exit(0)
    }
    handler.resume()
    _ = Unmanaged.passRetained(handler as AnyObject)
}

var lastClient: String?
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    let client = pipeline.connectedClient
    if client != lastClient {
        print(client.map { "Reading the feed: \($0)" } ?? "No app reading the feed.")
        lastClient = client
    }
}
RunLoop.main.run()
