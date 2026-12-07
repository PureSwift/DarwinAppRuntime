# DarwinAppRuntime

The iOS and macOS host for [AppRuntime](https://github.com/PureSwift/AppRuntime)
apps. An AppRuntime app is guest code only: a universal bundle with
`App.wasm` and native `libapp.a` slices. This repository is everything that
turns one into an app that runs on Apple platforms:

- the **host runtime**: `main`, the runtime core behind `rt.h`, the engines
  (native slice, wasm2c, and WasmKit for development) and the contract
  implementations over CoreBluetooth, CoreLocation, CoreMotion, CoreNFC,
  UIKit, URLSession and Foundation;
- the **SwiftUI renderer**, the player that turns the SwiftUI frontend's
  render IR into native views and sends user input back;
- the **packager**, `darwin-app`, which turns a universal bundle into a
  signed `.app` or `.ipa`.

**Status:** implemented. AppRuntime's `ExampleUI` packages with `darwin-app`
and runs in the iOS Simulator: it renders, and taps, typing, the lazy list
and navigation all reach the guest and back. It also packages and launches on
macOS. AppRuntime's sprite game, `ExampleSprites`, plays on macOS: its GL
surface draws the scene, a drag and the arrow keys move the ship, and it
played for minutes. Its sound hasn't been listened to, and it hasn't run in
the iOS Simulator yet. Framework paths that need hardware (Bluetooth, NFC, motion, location
fixes) are unit-tested through their mappings, and haven't run on a device.
Each design document lists where the implementation differs.

| Document | |
|---|---|
| [Host runtime](Documentation/HostRuntime.md) | Process model, engines, modules, start-up, contract implementations, threading, security |
| [SwiftUI renderer](Documentation/SwiftUIRenderer.md) | How the player maps the render IR to SwiftUI: store, nodes, modifiers, events and control sync, lazy rows, navigation |
| [Manifest and packager](Documentation/ManifestPackager.md) | `App.swift`, the portable manifest stage, and `darwin-app`'s pipeline: engine choice, linking, `Info.plist` and entitlements, signing |
| [Changes needed in AppRuntime](Documentation/AppRuntimeChanges.md) | What landed in AppRuntime first: host builds of `DynamicRuntime`, lower platform minimums, built-in contracts, simulator slices, the manifest stage, a shared wasm2c shim |

Targets iOS 15+ and macOS 12+, the oldest deployment targets current Xcode
accepts and AppRuntime's own minimums. AppRuntime's `ios-arm64`,
`ios-simulator` and `macos` slices are stamped lower, so they load on all of
them.

## Modules

| Module | |
|---|---|
| `DarwinHost` | Startup (`AppHost`), the app's `Info.plist` keys, the `Clock`, and the `Permissions`, `Bundle` and `Application` built-ins |
| `DarwinBluetooth`, `DarwinLocation`, `DarwinMotion`, `DarwinNFC`, `DarwinDevice`, `DarwinNetworking` | The contract implementations over CoreBluetooth, CoreLocation, CoreMotion, CoreNFC, UIKit / IOKit and URLSession |
| `DarwinUI` | The SwiftUI renderer |
| `DarwinWebKit` | `WebContent`: web pages in `WebView` views, over `WKWebView` |
| `DarwinFiles` | `Files`: the app's own files and its bundle's, through AppRuntime's `HostFiles` |
| `DarwinDefaults` | `Defaults`: the app's settings in a `UserDefaults` suite, through AppRuntime's `HostDefaults` |
| `DarwinModelStore` | `ModelStore`: the app's model stores in Core Data, through CoreModel's `CoreDataModel` and AppRuntime's `HostModelStore` |
| `DarwinDocuments` | `Documents`: the user's files through the platform's pickers and bookmarks, through AppRuntime's `HostDocuments` |
| `DarwinNotifications` | `Notifications` and `PushNotifications`: local notifications, their buttons and push, over `UNUserNotificationCenter` and APNs, through AppRuntime's `HostNotifications` |
| `DarwinMedia` | `MediaPlayback`: songs, podcasts and video over `AVPlayer`, what's playing on the lock screen and in Control Center, and `VideoPlayer` views, through AppRuntime's `HostMediaPlayback` |
| `DarwinAudio` | `AudioOutput`: a game's effects, music and generated sound, mixed by `AVAudioEngine` and decoded by `AVAudioFile`, through AppRuntime's `HostAudioOutput` |
| `DarwinBackgroundTasks` | `BackgroundTasks`: work the system runs while the app is closed, and time to finish something, over `BGTaskScheduler` and `beginBackgroundTask`, through AppRuntime's `HostBackgroundTasks` |
| `DarwinClipboard` | `Clipboard`: copying and pasting text, links and images through the system's pasteboard, through AppRuntime's `HostClipboard` |
| `DarwinText` | `TextStorage`: texts the host holds and the user edits, in `TextEditor` views over `UITextView` and `NSTextView`, through AppRuntime's `HostTextStorage` |
| `DarwinFonts` | `FontFace`: the system's fonts and the bundle's for a guest that draws text itself (glyphs, shaped lines, glyph images, outlines) over Core Text, through AppRuntime's `HostFontFace` |
| `DarwinSecrets`, `DarwinAuthentication` | `Secrets` and `WebAuthentication`: the app's secrets in the Keychain, and signing in with the system's browser, through AppRuntime's `HostSecrets` and `HostWebAuthentication` |
| `DarwinContacts` | `Contacts`: the user's address book through `CNContactStore`, through AppRuntime's `HostContacts` |
| `DarwinPhotos` | `Photos`: the user's photo library through PhotoKit, through AppRuntime's `HostPhotos`, and the renderer's `Photo` views from PhotoKit's thumbnails |
| `DarwinCamera` | `CameraCapture`: the device's cameras through `AVCaptureSession`, through AppRuntime's `HostCameraCapture`, and the renderer's `CameraPreview` views |
| `DarwinCalendar` | `Calendars`: the user's calendars and events through EventKit, through AppRuntime's `HostCalendars` |
| `DarwinGraphics`, `CDarwinGL` | `Surface`: OpenGL ES 2.0 in a `GLSurface` view, with touch, mouse and keyboard input |
| `DarwinHostApp` | The app's `main`: a SwiftUI app that starts the guest and shows its renderer. It also registers AppRuntime's `RuntimeFormatting` (`LocaleInfo`, `NumberFormat`, `DateFormat` over Foundation), which the Linux host shares |
| `DarwinPackager`, `darwin-app` | The packager |

## Building

The Swift 6.4.2 toolchain is pinned in `.swift-version`. AppRuntime comes
from GitHub; to build against a local checkout instead:

```sh
export APPRUNTIME_PATH=~/Developer/AppRuntime
```

```sh
swift build
swift test
```

## Packaging an app

Build a universal bundle with AppRuntime's `Scripts/guest.py bundle`, then:

```sh
swift build --product darwin-app
.build/out/Products/Debug/darwin-app validate App.app --platform ios-simulator
.build/out/Products/Debug/darwin-app run App.app --platform ios-simulator
.build/out/Products/Debug/darwin-app package App.app --platform ios --sign "Apple Distribution: …" --profile App.mobileprovision
.build/out/Products/Debug/darwin-app xcodeproj App.app --platform ios-simulator
```

`run` needs a booted simulator. Packaging builds the host for the platform
in `.build/darwin-app/<platform>` (about 1.3 GB). `--engine wasm2c`
translates `App.wasm` instead of using a native slice, which needs WABT
(`brew install wabt`) and AppRuntime's checkout (`APPRUNTIME_PATH` or
`--appruntime`).

`xcodeproj` writes `build/xcode/<platform>/<Executable>.xcodeproj`, for
debugging the host and the app in Xcode. Xcode resolves AppRuntime from
GitHub unless its environment has `APPRUNTIME_PATH`; to use a checkout,
quit Xcode and open the project with
`open --env APPRUNTIME_PATH=/path/to/AppRuntime -a Xcode build/xcode/ios-simulator/App.xcodeproj`.
The first build asks to trust the Bluetooth package's plugin.
