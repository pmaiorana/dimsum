# ShowHidden

Dims the Dock icons of hidden apps on macOS 27.

## Why

macOS used to have a hidden setting that made hidden apps' Dock icons translucent:

```sh
defaults write com.apple.dock showhidden -bool true
```

It shows at a glance which apps you've hidden with ⌘H. On macOS 27 the setting no longer does anything. ShowHidden brings the effect back without changing any system files or turning off System Integrity Protection.

## How it works

ShowHidden is a small menu bar app. It doesn't change the Dock. It draws a tinted, click-through layer on top of each hidden app's icon.

- It finds hidden apps through `NSWorkspace`.
- It finds where each icon sits through the Dock's Accessibility interface.
- Each overlay is cut to the shape of the app's icon (and its badge, if it has one), so it looks like the icon is dimmed rather than covered.
- Clicks pass through to the Dock.

It also handles:

- **Magnification.** Overlays fade out as the cursor approaches the Dock and fade back in once the icons settle.
- **Dock position and size.** Bottom, left and right, plus Docks that shrink to fit the screen.
- **Badges.** Notification badges are dimmed with the icon.

## Requirements

- macOS 27
- Accessibility permission (System Settings → Privacy & Security → Accessibility)

## Build and run

```sh
swiftc -O POC/ShowHidden.swift -o POC/showhidden
POC/showhidden
```

When run from a terminal, it uses the terminal's Accessibility permission.

## Menu bar options

- **Dim Hidden Apps:** turn dimming on or off.
- **Dim 30–70%:** how strong the dimming is.
- **Tint: Dark / Mid Grey / Light:** the overlay colour. Pick the one closest to your Dock's background, which changes with your wallpaper.

## Known limitations

- The tint colour is set by hand. Matching the Dock automatically would need Screen Recording permission.
- The Dock's layout rules (spacing and icon position) were measured on macOS 27 and may change in future versions.
- It can't go in the Mac App Store, because sandboxed apps can't read other apps' Accessibility information.

## Repo layout

- `POC/ShowHidden.swift`: the app.
- `Spike/dock-ax.swift`: the first test, which prints the Dock's Accessibility tree to check that icon positions are available.
- `PLAN.md`: the original plan.
