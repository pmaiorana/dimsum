// Spike: does an auto-hiding Dock report its position while it slides, and how soon after the cursor
// reaches the screen edge? Read-only: never moves the cursor or changes the Dock. Prints what to do.
// Build: swiftc -O Spike/dock-slide.swift -o <binary>     Run: <binary> <output file>
import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count > 1 else { print("usage: dock-slide <output file>"); exit(1) }
guard AXIsProcessTrusted() else { print("No Accessibility permission. Run this from a normal Ghostty tab."); exit(1) }
guard UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") == true else {
    print("Auto-hide is off. Press Option-Command-D to turn it on, then run this again."); exit(1)
}
guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { print("Dock not running"); exit(1) }

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func frame(_ el: AXUIElement) -> CGRect? {
    var out: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, [kAXPositionAttribute, kAXSizeAttribute] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
          let v = out as? [AnyObject], v.count == 2, v.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetValue(v[0] as! AXValue, .cgPoint, &p), AXValueGetValue(v[1] as! AXValue, .cgSize, &s) else { return nil }
    return CGRect(origin: p, size: s)
}
func text(_ r: CGRect?) -> String { r.map { String(format: "%.1f,%.1f %.1fx%.1f", $0.minX, $0.minY, $0.width, $0.height) } ?? "unreadable" }

let app = AXUIElementCreateApplication(dock.processIdentifier)
guard let list = (attr(app, kAXChildrenAttribute) as? [AXUIElement])?.first(where: { attr($0, kAXRoleAttribute) as? String == kAXListRole }) else {
    print("Can't read the Dock"); exit(1)
}

let steps: [(Double, String)] = [
    (0, "Keep the cursor away from the Dock."),
    (3, "Move to the Dock's edge so it slides in. Stay on it, then move away. Repeat 3 times."),
    (17, "Now press Control-F3 (or Control-Fn-F3) to show the Dock by keyboard, then Escape. Twice."),
    (29, "Done, saving."),
]
let start = ProcessInfo.processInfo.systemUptime
var next = 0, last = "", lines: [String] = [], reads = 0
lines.append("screens \(NSScreen.screens.map { "\($0.frame)" }) prefs tilesize \(UserDefaults(suiteName: "com.apple.dock")?.double(forKey: "tilesize") ?? 0)")
while true {
    let t = ProcessInfo.processInfo.systemUptime - start
    if next < steps.count, t >= steps[next].0 {
        print("\n>>> \(steps[next].1)")
        lines.append(String(format: "%.4f STEP %d", t, next))
        next += 1
        if next == steps.count { break }
    }
    let cursor = CGEvent(source: nil)?.location ?? .zero // top-left origin, like AX
    let items = attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? []
    let frames = items.compactMap(frame)
    let now = "list \(text(frame(list))) first \(text(frames.first)) longest \(String(format: "%.1f", frames.map { max($0.width, 0) }.max() ?? 0)) items \(frames.count)"
    reads += 1
    if now != last {
        lines.append(String(format: "%.4f cursor %.0f,%.0f %@", t, cursor.x, cursor.y, now))
        last = now
    }
    usleep(3000)
}
lines.append("reads \(reads)")
try lines.joined(separator: "\n").write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
print("Saved \(lines.count) lines.")
