// Spike: detect Show Desktop starting, using a tiny window of our own that macOS pushes aside with
// everyone else's. Which window settings make it move for Show Desktop but not for Mission Control?
// Triggers each one in and out. Build: swiftc -O Spike/show-desktop-signals.swift -o <binary>
// Findings (macOS 27.3): the Dock's AXExposeShowDesktop notification never arrives; no workspace or
// distributed notification does either. An ordinary window moves within ~30 ms for both.
import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let start = CACurrentMediaTime()
func log(_ s: String) { print(String(format: "%.3f %@", CACurrentMediaTime() - start, s)) }

let screen = NSScreen.screens[0].frame
let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
var windows: [(name: String, panel: NSPanel)] = []
for (i, (name, level, behavior, alpha)) in ([
    ("all spaces, above Dock", dockLevel + 1, [.canJoinAllSpaces, .ignoresCycle], 1),
    ("all spaces, above Dock, alpha 0", dockLevel + 1, [.canJoinAllSpaces, .ignoresCycle], 0),
    ("all spaces, normal level", 0, [.canJoinAllSpaces, .ignoresCycle], 1),
    ("all spaces, transient", 0, [.canJoinAllSpaces, .transient, .ignoresCycle], 1),
    ("all spaces, full screen too", dockLevel + 1, [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle], 1),
] as [(String, Int, NSWindow.CollectionBehavior, CGFloat)]).enumerated() {
    let p = NSPanel(contentRect: NSRect(x: screen.midX + CGFloat(i) * 10, y: screen.midY, width: 1, height: 1),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = false
    p.backgroundColor = .clear
    p.alphaValue = alpha
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.animationBehavior = .none
    p.level = NSWindow.Level(rawValue: level)
    p.collectionBehavior = behavior
    p.orderFrontRegardless()
    windows.append((name, p))
}

/// What the window server says, which includes moves it makes itself.
func describe(_ p: NSPanel) -> String {
    guard let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(p.windowNumber)) as? [[String: Any]])?.first,
          let b = w[kCGWindowBounds as String] as? [String: Double] else { return "missing" }
    return "\(Int(b["X"]!)),\(Int(b["Y"]!)) alpha \(w[kCGWindowAlpha as String] ?? "?") onscreen \(w[kCGWindowIsOnscreen as String] ?? "no")"
}

var last = windows.map { _ in "" }, first = windows.map { _ in true }, costs: [Double] = []
let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .nanoseconds(0))
timer.setEventHandler {
    for (i, w) in windows.enumerated() {
        let t = CACurrentMediaTime(), now = describe(w.panel)
        costs.append((CACurrentMediaTime() - t) * 1000)
        if now != last[i] { log("[\(i)] \(now)"); last[i] = now }
    }
}
for (i, w) in windows.enumerated() { log("[\(i)] = \(w.name)") }
timer.resume()

typealias Send = @convention(c) (CFString, Int32) -> Int32
let send = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSendNotification")!, to: Send.self)
for (delay, name, n) in [(1.5, "SHOW DESKTOP IN", "com.apple.showdesktop.awake"), (3.0, "SHOW DESKTOP OUT", "com.apple.showdesktop.awake"),
                         (5.0, "MISSION CONTROL IN", "com.apple.expose.awake"), (7.0, "MISSION CONTROL OUT", "com.apple.expose.awake")] {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { log("==== \(name)"); _ = send(n as CFString, 0) }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
    costs.sort()
    log(String(format: "one window read: median %.3f ms, 95%% %.3f ms", costs[costs.count / 2], costs[costs.count * 95 / 100]))
    exit(0)
}
app.run()
