# Viewfinder

A camera for the iOS Simulator. Apps see a **Back Camera** and a **Front Camera** through plain
AVFoundation (`AVCaptureDevice`, `AVCaptureSession`, preview layer, video data output, photo output,
movie output, barcode metadata), and the picture comes from your Mac: a still image, a looping
video, the Mac's webcam (or any other camera it sees), or a test pattern.

## Why the usual virtual-camera trick doesn't work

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

## Build

```bash
xcodegen generate
```

```bash
xcodebuild -project Viewfinder.xcodeproj -scheme Viewfinder -configuration Debug -derivedDataPath build/DerivedData build
```

This builds `Viewfinder.app` (with the dylib in its resources) and the `viewfinder` CLI (with the
dylib next to it) in `build/DerivedData/Build/Products/Debug/`.

## Use

1. Start a feed: open **Viewfinder.app**, a menu-bar app (the aperture icon; **Show Window…** opens
   the preview and picture settings), or run `viewfinder pattern` (also `image <file>`,
   `video <file>`, `camera [name]`).
2. Load the camera into a booted simulator, either by ticking it under **Simulators** in the menu-bar
   menu (or **Install** in the window), or with:

   ```bash
   viewfinder install <simulator-udid>
   ```

   This sets `DYLD_INSERT_LIBRARIES` in that simulator's launchd, so every app it launches afterwards
   gets the camera (relaunch apps that were already running). It lasts until the simulator shuts
   down. Installing is opt-in per simulator, because other work may be running in other simulators.
3. Run your app. No code changes are needed, as long as the app does not skip its camera code at
   compile time in the simulator (`#if targetEnvironment(simulator)`); check at run time instead,
   e.g. `AVCaptureDevice.default(for: .video) == nil`.

To remove it: **Remove** in the app, or `viewfinder uninstall <udid>`. To keep the camera out of one
process, launch it with `VIEWFINDER_DISABLE=1`. For per-frame timing in the simulator log, set
`VIEWFINDER_DEBUG=1`.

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

## Not yet verified

- Launching from Xcode with **Run** while the Main Thread Checker is on: Xcode sets its own
  `DYLD_INSERT_LIBRARIES` for that, which may replace the simulator-wide one. If the camera is missing
  there, add the dylib path to the scheme's `DYLD_INSERT_LIBRARIES` environment variable as well.
- Audio in recorded movies.

## Icons

`design/AppIcon-1024.png` and the asset catalog in `Host/App/Assets.xcassets` come from
`scripts/make-icons.py`, which cuts the app icon and the menu-bar template out of the artwork:

```bash
python3 scripts/make-icons.py "<artwork>.png" <output-folder>
```
