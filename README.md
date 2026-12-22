# dimsum

Dims the Dock icons of hidden apps on macOS 27.

## Why

macOS used to have a hidden setting that made hidden apps' Dock icons translucent:

```sh
defaults write com.apple.dock showhidden -bool true
```

It shows at a glance which apps you've hidden with ⌘H. On macOS 27 the setting no longer does anything. dimsum brings the effect back without changing any system files or turning off System Integrity Protection.

## How it works

dimsum runs in the background. It doesn't change the Dock. It draws a tinted, click-through layer on top of each hidden app's icon.

- It finds hidden apps through `NSWorkspace`.
- It finds where each icon sits through the Dock's Accessibility interface.
- Each overlay is cut to the shape of the app's icon (and its badge, if it has one), so it looks like the icon is dimmed rather than covered.
- Clicks pass through to the Dock.

It also handles:

- **Magnification.** Overlays move and grow with their icons.
- **Auto-hide.** Overlays slide in and out with the Dock.
- **Apps joining or leaving the Dock.** When an app launches or quits, the Dock slides and resizes its icons. Overlays fade out and come back once the icons stop moving.
- **Dock position and size.** Bottom, left and right, plus Docks that shrink to fit the screen.
- **Badges.** Notification badges are dimmed with the icon.

## Install

1. Download `dimsum-<version>.zip` from the [latest release](https://github.com/pmaiorana/dimsum/releases/latest), unzip it, and move `dimsum.app` to Applications.
2. Open it. macOS asks for permission: turn on **dimsum** in System Settings → Privacy & Security → Device Control and Data Access (Accessibility in older versions of macOS). Dimming starts once it's on.

It updates itself from then on.

## Requirements

- macOS 27
- Device Control and Data Access permission (System Settings → Privacy & Security → Device Control and Data Access)

## Build and run

```sh
POC/build-app.sh [signing identity]
open build/dimsum.app
```

The build script downloads the pinned Sparkle release into `Vendor/` (not committed) and checks its hash. On first launch, grant dimsum Device Control and Data Access permission. With no signing identity the build is signed ad-hoc, which loses the permission on every rebuild. Pass a certificate's SHA-1 (from `security find-identity -v -p codesigning`) to keep it.

Set `DIMSUM_LOG=1` to log hover, fade and refresh events to stderr.

## Updates and releases

dimsum updates itself with [Sparkle](https://sparkle-project.org). It checks `appcast.xml` in this repo once a day; each version's download is attached to a GitHub Release. Every update is signed with a private key kept in the maintainer's login Keychain, and the app checks it against `SUPublicEDKey` in `Info.plist`.

To publish a release:

```sh
POC/release.sh <version>
```

It archives `dimsum.xcodeproj`, signs it with Developer ID and notarizes it through the Apple account signed in to Xcode (the same as Organizer's Direct Distribution, so no local certificate or notarytool credentials are needed), staples the app, zips it, adds it to `appcast.xml`, publishes the GitHub Release, and commits and pushes the appcast.

To test an update without publishing, serve a test appcast locally and launch with `DIMSUM_FEED_URL`:

```sh
open --env DIMSUM_FEED_URL=http://127.0.0.1:8123/appcast.xml build/dimsum.app
```

## Settings

dimsum has no menu bar icon. Open the app to show its settings window; it also appears in the Dock while the window is open. When macOS starts it at login, it stays in the background.

- **The switch at the top:** turns dimming on or off.
- **Preview:** a small Dock that shows how the current opacity and tint look.
- **Opacity:** how strong the dimming is, 30–70%.
- **Tint:** Dark, Default or Light. Pick the one closest to your Dock's background, which changes with your wallpaper.
- **Light and dark mode:** each keeps its own opacity and tint. The window shows and changes the ones for the mode you're in, and dimsum switches when your Mac does.
- **Open at login:** on by default.
- **Check for updates automatically:** on by default. **Check for Updates…** checks now.
- **Done** (or ⌘W or ⌘Q): closes the window and leaves dimsum running. To stop it, hold **Option** in its app menu and choose **Quit Completely** (⌥⌘Q), or use its Dock icon's menu while the window is open.

## Known limitations

- The tint colour is set by hand. Matching the Dock automatically would need Screen Recording permission.
- The Dock's layout rules (spacing and icon position) were measured on macOS 27 and may change in future versions.
- It can't go in the Mac App Store, because sandboxed apps can't read other apps' Accessibility information.

## Repo layout

- `POC/Dimsum.swift`: the app.
- `POC/Info.plist`, `POC/build-app.sh`: the app bundle and its build script.
- `POC/fetch-sparkle.sh`: downloads the pinned Sparkle release. `POC/release.sh`: publishes a release.
- `dimsum.xcodeproj`, `POC/ExportOptions.plist`, `POC/wait-notarized.sh`: the Xcode project and export settings used for releases, and a helper that waits for Apple's notarization.
- `appcast.xml` (once the first release is out): the update feed Sparkle reads.
- `POC/AppIcon.icns`: the app icon. Its sources are in `POC/Icon/`: `DimSum.svg`, a 1024 px PNG, and an `AppIcon.appiconset` for an Xcode asset catalog.
- `Spike/dock-ax.swift`: the first test, which prints the Dock's Accessibility tree to check that icon positions are available.
- `Spike/dock-notifications.swift`: lists which Accessibility notifications the Dock sends. Only items added and removed, selection and focus, so dimsum still checks the Dock twice a second.
- `PLAN.md`: the original plan.

## License

MIT. See [LICENSE](LICENSE).
