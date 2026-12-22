// Spike: which kinds of window keep updating on screen while Show Desktop or Mission Control animates?
// Each row is a window with a white marker that moves (or a white bar that blinks). It triggers Show
// Desktop and Mission Control twice each (in and out) and never touches the cursor. Record it with:
//   screencapture -x -V 13 -R 80,150,400,<rows * 26> out.mov
// Build: swiftc -O Spike/window-freeze.swift -o <binary>
import AppKit
import Metal
import QuartzCore

setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let primary = NSScreen.screens[0].frame
let left: CGFloat = 80, top: CGFloat = 150, width: CGFloat = 400, height: CGFloat = 24, pitch: CGFloat = 26, marker: CGFloat = 20
let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
let standard: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

func row(_ i: Int) -> NSRect { NSRect(x: left, y: primary.maxY - top - CGFloat(i) * pitch - height, width: width, height: height) }

func panel(_ frame: NSRect, level: Int = dockLevel + 1, behavior: NSWindow.CollectionBehavior = standard, color: NSColor = .black) -> NSPanel {
    let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = true
    p.backgroundColor = color
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.level = NSWindow.Level(rawValue: level)
    p.collectionBehavior = behavior
    p.animationBehavior = .none
    p.contentView!.wantsLayer = true
    p.orderFrontRegardless()
    return p
}

func addMarker(_ p: NSPanel) -> CALayer {
    let l = CALayer()
    l.backgroundColor = NSColor.white.cgColor
    l.frame = CGRect(x: 0, y: 2, width: marker, height: marker)
    p.contentView!.layer!.addSublayer(l)
    return l
}

var names: [String] = []
var updates: [(CGFloat, Double) -> Void] = [] // marker x, time
var keep: [NSPanel] = []
func add(_ name: String, _ make: (NSRect) -> (NSPanel, (CGFloat, Double) -> Void)) {
    let (p, update) = make(row(names.count))
    names.append(name); keep.append(p); updates.append(update)
}
func layerRow(_ name: String, level: Int = dockLevel + 1, behavior: NSWindow.CollectionBehavior = standard) {
    add(name) { r in
        let p = panel(r, level: level, behavior: behavior), l = addMarker(p)
        return (p, { x, _ in l.frame.origin.x = x })
    }
}

layerRow("same as dimsum")
layerRow("level: Dock", level: dockLevel)
layerRow("level: pop-up menu", level: Int(CGWindowLevelForKey(.popUpMenuWindow)))
layerRow("level: screen saver", level: Int(CGWindowLevelForKey(.screenSaverWindow)))
layerRow("level: shielding", level: Int(CGShieldingWindowLevel()))
layerRow("not stationary", behavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle])
layerRow("all applications", behavior: [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle])
add("animation already running") { r in
    let p = panel(r), l = addMarker(p)
    let a = CABasicAnimation(keyPath: "position.x")
    a.fromValue = marker / 2; a.toValue = width - marker / 2
    a.duration = 1; a.repeatCount = .infinity
    l.add(a, forKey: "move")
    return (p, { _, _ in })
}
add("moving the window itself") { r in
    let p = panel(NSRect(x: r.minX, y: r.minY + 2, width: marker, height: marker), color: .white)
    return (p, { x, _ in p.setFrameOrigin(NSPoint(x: r.minX + x, y: r.minY + 2)) })
}
add("blink: window alpha") { r in
    let p = panel(r, color: .white)
    return (p, { _, t in p.alphaValue = Int(t * 10) % 2 == 0 ? 1 : 0 })
}
add("blink: window order") { r in
    let p = panel(r, color: .white)
    var shown = true
    return (p, { _, t in
        let want = Int(t * 10) % 2 == 0
        if want != shown { shown = want; if want { p.orderFrontRegardless() } else { p.orderOut(nil) } }
    })
}
if let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() {
    add("Metal") { r in
        let p = panel(r), layer = CAMetalLayer()
        let w = Int(width), h = Int(height), bytes = w * 4
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        layer.drawableSize = CGSize(width: w, height: h)
        layer.allowsNextDrawableTimeout = true
        p.contentView!.layer!.addSublayer(layer)
        // On its own thread: waiting for a drawable can block for a second in Mission Control.
        let thread = DispatchQueue(label: "metal", qos: .userInteractive), idle = DispatchSemaphore(value: 1)
        return (p, { x, _ in
            guard idle.wait(timeout: .now()) == .success else { return }
            thread.async { defer { idle.signal() }
            guard let buffer = device.makeBuffer(length: bytes * h), let drawable = layer.nextDrawable(),
                  let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return }
            let px = buffer.contents().bindMemory(to: UInt32.self, capacity: w * h)
            for y in 0..<h { for i in 0..<w { px[y * w + i] = i >= Int(x) && i < Int(x + marker) ? 0xFFFF_FFFF : 0xFF00_0000 } }
            blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: bytes, sourceBytesPerImage: bytes * h,
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: drawable.texture,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            commands.present(drawable)
            commands.commit()
            }
        })
    }
}
for (i, n) in names.enumerated() { print("row \(i): \(n)") }

let start = CACurrentMediaTime()
func log(_ s: String) { print(String(format: "%.3f %@", CACurrentMediaTime() - start, s)) }

var last = start
let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .nanoseconds(0))
timer.setEventHandler {
    let now = CACurrentMediaTime()
    if now - last > 0.04 { log("late by \(Int((now - last) * 1000)) ms") }
    last = now
    let t = now - start, x = CGFloat(t.truncatingRemainder(dividingBy: 1)) * (width - marker)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for update in updates { update(x, t) }
    CATransaction.commit()
}
timer.resume()

// Private call, for this test only: running Mission Control.app didn't trigger anything on macOS 27.3.
typealias SendNotification = @convention(c) (CFString, Int32) -> Int32
guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSendNotification") else { // RTLD_DEFAULT
    print("CoreDockSendNotification not found"); exit(1)
}
let send = unsafeBitCast(symbol, to: SendNotification.self)
for (delay, name, notification) in [(3.0, "Show Desktop in", "com.apple.showdesktop.awake"), (5.0, "Show Desktop out", "com.apple.showdesktop.awake"),
                                    (7.0, "Mission Control in", "com.apple.expose.awake"), (9.0, "Mission Control out", "com.apple.expose.awake")] {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { log("\(name) result=\(send(notification as CFString, 0))") }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 14) { exit(0) }
app.run()
