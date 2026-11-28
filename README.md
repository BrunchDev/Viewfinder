<p align="center">
  <img src="design/AppIcon-1024.png" width="112" height="112" alt="Viewfinder icon">
</p>

<h1 align="center">Viewfinder</h1>

<p align="center">A camera for the iOS Simulator.</p>

<p align="center">
  <a href="https://github.com/BrunchDev/Viewfinder/releases/latest">Download</a> ·
  <a href="#use">How to use</a> ·
  <a href="https://github.com/BrunchDev/Viewfinder/issues">Feedback</a>
</p>

<p align="center">
  <a href="https://github.com/BrunchDev/Viewfinder/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/BrunchDev/Viewfinder?label=release"></a>
  <img alt="macOS 15 or later" src="https://img.shields.io/badge/macOS-15%2B-blue">
  <a href="https://github.com/BrunchDev/Viewfinder/actions/workflows/build.yml"><img alt="Build" src="https://github.com/BrunchDev/Viewfinder/actions/workflows/build.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-green"></a>
</p>

The iOS Simulator has no camera, so camera screens are usually tested on a device. Viewfinder gives every
app in the simulator a **Back Camera** and a **Front Camera** through plain AVFoundation, fed from your Mac:
a still image, a looping video, the Mac's webcam (or any camera it sees), or a test pattern.

No code changes and no SDK: your app's existing `AVCaptureSession` code, or any library built on it, just
works. Photos, movies, barcode scanning and the preview layer all behave like on an iPhone.

## Install

Download **Viewfinder.dmg** from the [latest release](https://github.com/BrunchDev/Viewfinder/releases/latest),
open it and drag Viewfinder to Applications. It is signed and notarized by Brunch Development.

Requires macOS 15 or later and Xcode with an iOS Simulator runtime.

<details>
<summary>Command-line tool</summary>

The same release has **viewfinder-cli.zip**: the `viewfinder` command and the camera library, which must stay
in the same folder. Unzip it somewhere on your `PATH`, for example:

```bash
unzip viewfinder-cli.zip -d ~/.local/bin
```

</details>

## Use

1. Open **Viewfinder**. It lives in the menu bar (the aperture icon). Pick a source: test pattern, image,
   video or a camera. **Show Window…** opens a preview and the picture settings.
2. Boot a simulator, then tick it under **Simulators** in the menu. Viewfinder loads the camera into every
   app that simulator launches from then on. Relaunch apps that were already running.
3. Run your app and open its camera.

That's all. Untick the simulator, or shut it down, to remove the camera again. Apps launched after that see
no camera; apps that were already running keep their camera but show a "Camera removed" card until you
relaunch them or tick the simulator again. Viewfinder only touches the simulators you tick, so other work in
other simulators is left alone.

> [!NOTE]
> Viewfinder works when your app checks for a camera at run time, for example
> `AVCaptureDevice.default(for: .video) == nil`. Code skipped at compile time with
> `#if targetEnvironment(simulator)` never asks for a camera, so it can't get one.

The cameras only appear while a feed is running. With Viewfinder closed, apps see no camera, as in any
simulator, and fall back to whatever they do without one.

### From the terminal

```bash
viewfinder pattern                     # or: image <file>, video <file>, camera [name]
viewfinder install <simulator-udid>    # load the camera into a booted simulator
viewfinder uninstall <simulator-udid>
```

Environment variables, set on the app being tested:

| Variable | Effect |
| --- | --- |
| `VIEWFINDER_DISABLE=1` | Keep the camera out of this process |
| `VIEWFINDER_ALWAYS_SHOW=1` | List the cameras even with no feed (they show a "No feed from your Mac" card) |
| `VIEWFINDER_DEBUG=1` | Log per-frame timing to the simulator log |

## What's emulated

| AVFoundation | Behaviour |
| --- | --- |
| Discovery, `default(for:)`, `devices` | Back and Front wide-angle cameras |
| Permission | Camera access reports authorized |
| Session presets | Buffer size follows the preset (e.g. `.photo` 1920×1440, `.hd1920x1080`) |
| Zoom, ramps | Centre crop, 1–10× |
| Exposure bias / custom exposure | Brightens or darkens the picture |
| Focus, white balance, torch | Accepted and reported back; no visible effect, no torch |
| Video data output | 420f (default), 420v or BGRA; `alwaysDiscardsLateVideoFrames` respected |
| Photo output | JPEG or HEIC with EXIF orientation; delegate callbacks in the usual order |
| Movie output | H.264 `.mov`/`.mp4`; no audio track yet |
| Metadata output | QR and barcodes, found with Vision |
| Preview layer | Shows the feed; front camera mirrored like a device |

## How it works

Tools that register a macOS virtual camera (a CMIO extension) never reach the simulator: in iOS 27's
simulator `AVCaptureDevice.DiscoverySession` still returns no devices at all. So Viewfinder puts the
camera inside the simulator app instead:

- **`ViewfinderSimCamera.dylib`** (`SimCamera/`, Objective-C) is loaded into apps the simulator
  launches. It adds fake devices to AVFoundation and runs any session that uses one. It renders frames
  the way an iPhone sensor delivers them (landscape buffers, turned by the connection's rotation angle),
  so code written for a real device shows them upright. Photos carry the right EXIF orientation;
  movies are written sensor-oriented with a rotation transform, like a device's.
- **The Mac side** (`Host/`) publishes upright BGRA frames into a POSIX shared-memory segment
  (`Shared/vf_feed.c`), which simulator processes can open because they run on the Mac's kernel.
- The cameras only appear while a feed is running. With Viewfinder closed, AVFoundation reports no
  camera, as in any simulator, so an app falls back to whatever it does without one. (Set
  `VIEWFINDER_ALWAYS_SHOW=1` to list them anyway; they then show a "No feed from your Mac" card.)


## Known limits

- Recorded movies have no audio track yet.
- Focus, white balance and torch are accepted but have no visible effect.
- Launching from Xcode with **Run** while the Main Thread Checker is on is not verified: Xcode sets its own
  `DYLD_INSERT_LIBRARIES` for that, which may replace Viewfinder's. If the camera is missing there, add the
  library path (`~/Library/Application Support/Viewfinder/ViewfinderSimCamera.dylib`) to the scheme's
  `DYLD_INSERT_LIBRARIES` environment variable as well.
- Viewfinder fills in parts of AVFoundation's private state, so a new Xcode can break it. Tested with
  Xcode 27.2 and the iOS 27.0 simulator; please [open an issue](https://github.com/BrunchDev/Viewfinder/issues)
  if a newer one misbehaves.

## Build from source

```bash
brew install xcodegen
```

```bash
xcodegen generate
```

```bash
xcodebuild -project Viewfinder.xcodeproj -scheme Viewfinder -configuration Debug -derivedDataPath build/DerivedData build
```

This builds `Viewfinder.app` (with the camera library in its resources) and the `viewfinder` command (with
the library next to it) in `build/DerivedData/Build/Products/Debug/`. See [CONTRIBUTING.md](CONTRIBUTING.md)
for signing and how the code is laid out.

## Contribute

Bug reports and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first.

## Privacy & license

Viewfinder runs entirely on your Mac. It collects nothing and makes no network requests; the camera picture
goes from the Mac to the simulator through shared memory and nowhere else.

[MIT License](LICENSE) © Brunch Development.
