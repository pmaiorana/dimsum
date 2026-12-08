# showhidden

Dims the Dock icons of hidden apps on macOS 27.

## Why

macOS used to have a hidden setting that made hidden apps' Dock icons translucent:

```sh
defaults write com.apple.dock showhidden -bool true
```

It shows at a glance which apps you've hidden with ⌘H. On macOS 27 the setting no longer does anything. showhidden brings the effect back without changing any system files or turning off System Integrity Protection.

## How it works

showhidden runs in the background. It doesn't change the Dock. It draws a tinted, click-through layer on top of each hidden app's icon.

- It finds hidden apps through `NSWorkspace`.
- It finds where each icon sits through the Dock's Accessibility interface.
- Each overlay is cut to the shape of the app's icon (and its badge, if it has one), so it looks like the icon is dimmed rather than covered.
- Clicks pass through to the Dock.

It also handles:

- **Magnification.** Overlays fade out as the cursor approaches the Dock and fade back in once the icons settle.
- **Apps joining or leaving the Dock.** When an app launches or quits, the Dock slides and resizes its icons. Overlays fade out and come back once the icons stop moving.
- **Dock position and size.** Bottom, left and right, plus Docks that shrink to fit the screen.
- **Badges.** Notification badges are dimmed with the icon.

## Requirements

- macOS 27
- Accessibility permission (System Settings → Privacy & Security → Accessibility)

## Build and run

```sh
POC/build-app.sh [signing identity]
open build/showhidden.app
```

On first launch, grant showhidden Accessibility permission, then open it again. With no signing identity the build is signed ad-hoc, which loses the permission on every rebuild. Pass a certificate's SHA-1 (from `security find-identity -v -p codesigning`) to keep it.

For quick testing you can also build and run a bare binary, which uses the terminal's Accessibility permission:

```sh
swiftc -O POC/ShowHidden.swift -o POC/showhidden
POC/showhidden
```

Set `SHOWHIDDEN_LOG=1` to log hover, fade and refresh events to stderr.

## Settings

showhidden has no menu bar icon. Open the app to show its settings window; it also appears in the Dock while the window is open. When macOS starts it at login, it stays in the background.

- **Enabled:** turn dimming on or off.
- **Opacity:** how strong the dimming is, 30–70%.
- **Tint:** Dark, Default or Light. Pick the one closest to your Dock's background, which changes with your wallpaper.
- **Open at login:** on by default.
- **Quit:** stops showhidden. **Done** (or ⌘W) closes the window and leaves it running.

## Known limitations

- The tint colour is set by hand. Matching the Dock automatically would need Screen Recording permission.
- The Dock's layout rules (spacing and icon position) were measured on macOS 27 and may change in future versions.
- It can't go in the Mac App Store, because sandboxed apps can't read other apps' Accessibility information.

## Repo layout

- `POC/ShowHidden.swift`: the app.
- `POC/Info.plist`, `POC/build-app.sh`: the app bundle and its build script.
- `POC/AppIcon.icns`: the app icon, made by `POC/Icon/make-icon.swift`:
  ```sh
  swift POC/Icon/make-icon.swift /tmp/AppIcon.iconset
  iconutil -c icns /tmp/AppIcon.iconset -o POC/AppIcon.icns
  ```
- `Spike/dock-ax.swift`: the first test, which prints the Dock's Accessibility tree to check that icon positions are available.
- `Spike/dock-notifications.swift`: lists which Accessibility notifications the Dock sends. Only items added and removed, selection and focus, so showhidden still checks the Dock twice a second.
- `PLAN.md`: the original plan.
