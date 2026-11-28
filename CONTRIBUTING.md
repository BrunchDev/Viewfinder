# Contributing to Viewfinder

Thanks for helping. Bug reports, fixes and support for more AVFoundation APIs are all welcome.

## Build from source

You need macOS 15 or later, Xcode with an iOS Simulator runtime, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
```

```bash
xcodebuild -project Viewfinder.xcodeproj -scheme Viewfinder -configuration Debug -derivedDataPath build/DerivedData build
```

`project.yml` is the source of truth. Change it rather than the `.xcodeproj`, run `xcodegen generate`, and
commit both.

### Signing

Builds are signed ad-hoc, so no Apple developer account is needed. macOS asks for camera access again after
each rebuild, because an ad-hoc signature changes every time. To keep the permission, copy
`Config/Local.sample.xcconfig` to `Config/Local.xcconfig` and put your own identity in it. Git ignores that file.

## How it fits together

- `SimCamera/`: the Objective-C library loaded into simulator apps. `VFHooks.m` replaces AVFoundation
  methods, `VFFakes.m` holds the fake devices and inputs, `VFEngine.m` runs sessions and outputs,
  `VFRender.m` turns frames the way a sensor would.
- `Shared/vf_feed.c`: the shared-memory feed both sides use.
- `Host/Core`: frame sources, the feed publisher and the simulator installer, shared by the app and the CLI.
- `Host/App`: the menu-bar app. `Host/CLI`: the `viewfinder` command.

## Icons

`design/AppIcon-1024.png` and the asset catalog in `Host/App/Assets.xcassets` come from
`scripts/make-icons.py`, which cuts the app icon and the menu-bar template out of the artwork:

```bash
python3 scripts/make-icons.py "<artwork>.png" <output-folder>
```

## Pull requests

- Keep each pull request to one change, and say which Xcode and iOS Simulator versions you tested on.
- If you change what is emulated, update the table in the README.
- Debug the library with `VIEWFINDER_DEBUG=1` and read the simulator log
  (`xcrun simctl spawn booted log stream --predicate 'eventMessage CONTAINS "Viewfinder"'`).

By contributing you agree that your contribution is licensed under the MIT License.
