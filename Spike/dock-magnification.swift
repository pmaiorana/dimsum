// Spike: record the cursor and the Dock's icon positions while the user hovers the Dock, to check
// the magnification formula. Read-only: never moves the cursor or changes the Dock.
// Build: swiftc -O Spike/dock-magnification.swift -o <binary>
// Run:   <binary> rest                 print the resting layout and how long a read takes
//        <binary> record <file> [secs] wait for a hover, then record that many seconds (default 30)
import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

guard AXIsProcessTrusted() else { print("No Accessibility permission for this terminal."); exit(1) }
guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
    print("Dock not running"); exit(1)
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

/// Position and size in one round trip.
func frame(_ el: AXUIElement) -> CGRect? {
    var out: CFArray?
    let names = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
    guard AXUIElementCopyMultipleAttributeValues(el, names, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
          let v = out as? [AnyObject], v.count == 2, v.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetValue(v[0] as! AXValue, .cgPoint, &p), AXValueGetValue(v[1] as! AXValue, .cgSize, &s) else { return nil }
    return CGRect(origin: p, size: s)
}

let app = AXUIElementCreateApplication(dock.processIdentifier)
guard let list = (attr(app, kAXChildrenAttribute) as? [AXUIElement])?.first(where: { attr($0, kAXRoleAttribute) as? String == kAXListRole }),
      let items = attr(list, kAXChildrenAttribute) as? [AXUIElement], let rest = frame(list) else {
    print("Can't read the Dock"); exit(1)
}

func now() -> Double { ProcessInfo.processInfo.systemUptime }
func cursor() -> CGPoint { CGEvent(source: nil)?.location ?? .zero } // top-left origin, like AX
func numbers(_ r: CGRect?) -> [Double] { r.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? [] }

/// Cursor before and after, since reading every icon takes a while.
func sample() -> [String: Any] {
    let t0 = now(), c0 = cursor()
    let listFrame = numbers(frame(list))
    let frames = items.map { numbers(frame($0)) }
    let c1 = cursor(), t1 = now()
    return ["t0": t0, "t1": t1, "c0": [c0.x, c0.y], "c1": [c1.x, c1.y], "list": listFrame, "items": frames]
}

let args = CommandLine.arguments
switch args.dropFirst().first {
case "rest":
    print("cursor \(cursor()) list \(rest)")
    for (el, f) in zip(items, items.map(frame)) {
        print(attr(el, kAXSubroleAttribute) as? String ?? "?", f.map { "\($0)" } ?? "unreadable")
    }
    let times = (0..<100).map { _ in let t = now(); _ = sample(); return (now() - t) * 1000 }.sorted()
    print(String(format: "read time: median %.2f ms, 95%% %.2f ms, max %.2f ms", times[50], times[95], times[99]))
case "record" where args.count > 2:
    let seconds = args.count > 3 ? Double(args[3]) ?? 30 : 30
    let near = { let c = cursor(); return c.y > rest.minY - 20 && c.x > rest.minX - 40 && c.x < rest.maxX + 40 }
    guard !near() else { print("Move the cursor away from the Dock first."); exit(1) }
    var lines = [Any]()
    let kinds = items.map { attr($0, kAXSubroleAttribute) as? String ?? "?" }
    let prefs = UserDefaults(suiteName: "com.apple.dock")
    lines.append(["kinds": kinds, "tilesize": prefs?.double(forKey: "tilesize") ?? 0, "largesize": prefs?.double(forKey: "largesize") ?? 0])
    lines.append(sample()) // resting layout
    print("Waiting for a hover")
    let gaveUp = now() + 900
    while !near() {
        if now() > gaveUp { print("No hover within 15 minutes"); exit(1) }
        usleep(4000)
    }
    let end = now() + seconds
    while now() < end { lines.append(sample()); usleep(2000) }
    let text = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
    try text.write(toFile: args[2], atomically: true, encoding: .utf8)
    print("Recorded \(lines.count - 2) samples")
default:
    print("usage: rest | record <file> [seconds]")
}
