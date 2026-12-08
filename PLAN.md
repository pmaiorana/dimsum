# showhidden — Plan

Dim hidden apps in the Dock on macOS 27, where `defaults write com.apple.dock showhidden` no longer works.

## Approach

A menu bar app that draws a semi-transparent overlay on top of each hidden app's Dock icon. It makes no system changes and doesn't need SIP turned off.

## How it works

1. **Find which apps are hidden**
   - `NSWorkspace.shared.runningApplications` → `isHidden`.
   - Watch `NSWorkspace.didHideApplicationNotification` / `didUnhideApplicationNotification`, plus app launch and quit.

2. **Find where each icon is**
   - Use the Accessibility API on the Dock process (`com.apple.dock`): `AXUIElementCreateApplication(dockPID)` → `AXList` → child `AXDockItem`s.
   - For each item, read the title or URL (to match it to the app), `AXPosition` and `AXSize`.
   - Match items to running apps by bundle URL (more reliable than title).

3. **Draw the overlays**
   - One borderless `NSPanel` per hidden app, placed over the icon's frame.
   - Window level just above the Dock (`CGWindowLevelForKey(.dockWindow) + 1`).
   - `ignoresMouseEvents = true` so clicks pass through to the Dock.
   - `collectionBehavior`: `.canJoinAllSpaces`, `.stationary`, `.fullScreenAuxiliary`.
   - Fill: a rounded rectangle in the Dock's background colour at about 50% opacity. Tune this so it looks like the old dimming.

4. **Keep positions in sync**
   - Use `AXObserver` on the Dock for move, resize and created/destroyed notifications.
   - Re-check positions after app launch/quit, display changes (`NSApplication.didChangeScreenParametersNotification`) and Dock preference changes.
   - Fallback: if notifications miss changes, poll every ~0.5 s, and only while something is hidden.

## Edge cases

| Case | Handling |
|---|---|
| Dock auto-hide | Hide overlays when the Dock is off-screen (its AX frame is outside the screen, or the item frames are missing) |
| Magnification | Positions change while the cursor is over the Dock. Hide overlays during hover, or accept some lag |
| Dock on left/right side | Works from the AX frames, but test it |
| Mission Control / full screen | Check whether the overlays hide properly |
| Multiple displays | The Dock moves between screens. Re-check positions on screen change |
| Light/dark mode | Pick the overlay colour based on appearance |

## Permissions and setup

- Accessibility permission (`AXIsProcessTrustedWithOptions` prompt on first launch).
- No sandbox (App Store sandboxing blocks the Accessibility API on other apps), so distribute outside the App Store.
- `LSUIElement = YES` (no Dock icon of its own). Add a menu bar item to quit, plus a launch-at-login toggle (`SMAppService`).

## First step

Spike before building anything else: a script or small app that prints the Dock's AX tree on macOS 27, to confirm `AXDockItem` positions are still exposed. If they aren't, this approach doesn't work.

## Open questions

- Is overlay dimming close enough to the old look, or does it look like a smudge?
- How should magnification be handled: hide overlays during hover, or track positions live?
