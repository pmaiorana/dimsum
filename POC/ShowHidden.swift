// ShowHidden: dim hidden apps' Dock icons with click-through overlays.
// Build: swiftc -O POC/ShowHidden.swift -o POC/showhidden
// Run:   POC/showhidden   (the launching terminal needs Accessibility permission)
import AppKit
import ApplicationServices

// MARK: - Dock accessibility

struct DockIcon {
    let element: AXUIElement
    let url: URL
    let frame: CGRect // AX coordinates: origin top-left of the primary screen
    let badge: String? // Badge text, e.g. "3"
}

/// Reads the Dock through Accessibility. Each call is a round trip to the Dock process,
/// so reads are batched and the list element is cached.
enum DockAX {
    private static var cachedPID: pid_t = 0
    private static var cachedList: AXUIElement?

    static var dockPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    }

    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        values(el, [kAXPositionAttribute, kAXSizeAttribute]).flatMap { frame(position: $0[0], size: $0[1]) }
    }

    /// Several attributes in one round trip. Missing ones come back as nil.
    static func values(_ el: AXUIElement, _ names: [String]) -> [AnyObject?]? {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
              let array = out as? [AnyObject], array.count == names.count else { return nil }
        // Missing attributes are returned as AXValues holding an error.
        return array.map { v in
            CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(v as! AXValue) == .axError ? nil : v
        }
    }

    static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &pt),
              AXValueGetValue(size as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    /// The Dock's icon list, cached until the Dock restarts or the element stops answering.
    static func list() -> AXUIElement? {
        guard let pid = dockPID else { return nil }
        if pid == cachedPID, let cachedList { return cachedList }
        let app = AXUIElementCreateApplication(pid)
        let found = (attr(app, kAXChildrenAttribute) as? [AXUIElement])?
            .first { attr($0, kAXRoleAttribute) as? String == "AXList" }
        cachedPID = pid
        cachedList = found
        return found
    }

    static func invalidate() { cachedList = nil; cachedPID = 0 }

    /// Cheap check for layout changes: the list's frame and item count (two round trips).
    static func signature() -> String? {
        guard let list = list(), let f = frame(list) else { invalidate(); return nil }
        var count: CFIndex = 0
        AXUIElementGetAttributeValueCount(list, kAXChildrenAttribute as CFString, &count)
        return "\(f) \(count)"
    }

    static func badge(_ el: AXUIElement) -> String? {
        (attr(el, "AXStatusLabel") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// App items in the Dock, plus the Dock list's own frame. One round trip per item.
    static func appItems() -> (list: CGRect?, items: [DockIcon]) {
        guard let list = list(), let listFrame = frame(list) else { invalidate(); return (nil, []) }
        let names = [kAXSubroleAttribute, kAXURLAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXStatusLabel"]
        let items = (attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { el -> DockIcon? in
            guard let v = values(el, names),
                  v[0] as? String == "AXApplicationDockItem",
                  let url = v[1] as? URL,
                  let f = frame(position: v[2], size: v[3]) else { return nil }
            let badge = (v[4] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return DockIcon(element: el, url: url.standardizedFileURL, frame: f, badge: badge)
        }
        return (listFrame, items)
    }
}

/// Debug log to stderr (unbuffered), only when SHOWHIDDEN_LOG is set.
let logging = ProcessInfo.processInfo.environment["SHOWHIDDEN_LOG"] != nil
let logStart = Date()
func log(_ s: @autoclosure () -> String) {
    guard logging else { return }
    fputs(String(format: "%.3f ", Date().timeIntervalSince(logStart)) + s() + "\n", stderr)
}

// MARK: - Settings

enum Settings {
    static var opacity: CGFloat {
        get { UserDefaults.standard.object(forKey: "opacity") as? CGFloat ?? 0.5 }
        set { UserDefaults.standard.set(newValue, forKey: "opacity") }
    }
    /// Grey level of the tint (0 = black, 1 = white). Should match the Dock background.
    static var tintWhite: CGFloat {
        get { UserDefaults.standard.object(forKey: "tintWhite") as? CGFloat ?? 0.36 }
        set { UserDefaults.standard.set(newValue, forKey: "tintWhite") }
    }
    /// Pixels of icon inside each Dock item; item width = tilesize + spacing.
    static var tileSize: CGFloat { dock("tilesize") as? CGFloat ?? 48 }
    static var magnifies: Bool { dock("magnification") as? Bool ?? false }
    static var largeSize: CGFloat { dock("largesize") as? CGFloat ?? 128 }

    private static func dock(_ key: String) -> Any? {
        UserDefaults(suiteName: "com.apple.dock")?.object(forKey: key)
    }
}

// MARK: - Overlay

final class OverlayView: NSView {
    var icon: NSImage?
    var tint: NSColor = .black
    var badge: String?
    /// Where the icon sits inside the view. Not the full bounds: windows snap to whole points,
    /// so the window is rounded outward and the icon is drawn at its exact fractional spot.
    var iconRect: NSRect = .zero

    override func draw(_ dirtyRect: NSRect) {
        guard let icon, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Icon shape (plus badge) as a mask, filled with the tint colour.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: iconRect)
        if let badge { NSColor.black.setFill(); badgePath(for: badge).fill() }
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(tint.cgColor)
        ctx.fill(bounds)
        ctx.endTransparencyLayer()
    }

    /// The Dock's badge: a circle 0.39× the icon size, flush with the icon's top-right corner
    /// (measured on macOS 27). Longer text widens it into a pill that grows to the left (estimated).
    func badgePath(for text: String) -> NSBezierPath {
        let d = iconRect.width * 0.39
        let font = NSFont.systemFont(ofSize: d * 0.6, weight: .medium)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
        let w = max(d, textWidth + d * 0.6)
        let r = NSRect(x: iconRect.maxX - w, y: iconRect.maxY - d, width: w, height: d)
        return NSBezierPath(roundedRect: r, xRadius: d / 2, yRadius: d / 2)
    }
}

final class Overlay {
    let panel: NSPanel
    let view = OverlayView()

    init(url: URL) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = view
        // Fades run on the view's layer with Core Animation, not on the window's alpha: AppKit's window
        // fade mishandles being interrupted (a reversed fade could later finish instantly).
        view.wantsLayer = true
        view.icon = NSWorkspace.shared.icon(forFile: url.path)
    }

    func update(frame: NSRect, tint: NSColor, badge: String?) {
        place(frame)
        if view.tint != tint { view.tint = tint; view.needsDisplay = true }
        if view.badge != badge { view.badge = badge; view.needsDisplay = true }
        show()
    }

    /// How far the dimming shape extends past the computed icon edge. When the Dock shrinks to fit,
    /// it rounds icon sizes in ways that leave up to ~0.5 pt of the icon's rim uncovered otherwise.
    /// The overhang falls on the Dock background, close in colour to the tint.
    static let bleed: CGFloat = 0.5

    /// Move the overlay to an icon frame (Cocoa coordinates) without changing visibility.
    func place(_ iconFrame: NSRect) {
        let frame = iconFrame.insetBy(dx: -Self.bleed, dy: -Self.bleed)
        let x = frame.minX.rounded(.down), y = frame.minY.rounded(.down)
        let outer = NSRect(x: x, y: y, width: (frame.maxX - x).rounded(.up), height: (frame.maxY - y).rounded(.up))
        let inner = frame.offsetBy(dx: -outer.minX, dy: -outer.minY)
        if panel.frame != outer { panel.setFrame(outer, display: false) }
        if view.iconRect != inner { view.iconRect = inner; view.needsDisplay = true }
    }

    // SHOWHIDDEN_FADE_IN / SHOWHIDDEN_FADE_OUT override the fade lengths in seconds, for testing.
    static let fadeIn: TimeInterval = ProcessInfo.processInfo.environment["SHOWHIDDEN_FADE_IN"].flatMap(Double.init) ?? 0.2
    static let fadeOut: TimeInterval = ProcessInfo.processInfo.environment["SHOWHIDDEN_FADE_OUT"].flatMap(Double.init) ?? 0.2
    private var shown = false
    private var fadeID = 0 // only the latest fade's completion counts

    /// What's on screen right now, including mid-fade.
    private var opacity: Float {
        guard let layer = view.layer else { return 0 }
        return layer.presentation()?.opacity ?? layer.opacity
    }

    func show() {
        guard !shown else { return }
        log("show \(panel.frame.minX) visible=\(panel.isVisible) opacity=\(opacity)")
        shown = true
        if !panel.isVisible {
            setOpacity(0)
            panel.orderFrontRegardless()
        }
        // Ease in-out: ease-out jumps a third of the way in the first frame and reads as instant.
        fade(to: 1, duration: Self.fadeIn, timing: CAMediaTimingFunction(name: .easeInEaseOut))
    }

    func setBadge(_ badge: String?) {
        if view.badge != badge { view.badge = badge; view.needsDisplay = true }
    }

    func hide(then done: (() -> Void)? = nil) {
        guard shown else { done?(); return }
        log("hide \(panel.frame.minX) opacity=\(opacity)")
        shown = false
        // Strong capture: a removed overlay must live until its fade finishes.
        // Drop most of the dimming in the first few frames (so a misplaced overlay is faint),
        // then a soft tail so it still reads as a fade.
        fade(to: 0, duration: Self.fadeOut, timing: CAMediaTimingFunction(controlPoints: 0.05, 0.7, 0.35, 1)) { [self] in
            guard !self.shown else { return }
            self.panel.orderOut(nil)
            done?()
        }
    }

    /// Set opacity immediately, cancelling any fade.
    private func setOpacity(_ value: Float) {
        fadeID += 1
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: "fade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = value
        CATransaction.commit()
    }

    /// Fade from whatever is on screen now. A new fade replaces the running one, and only the
    /// latest fade's completion runs.
    private func fade(to target: Float, duration: TimeInterval,
                      timing: CAMediaTimingFunction, done: (() -> Void)? = nil) {
        let from = opacity // read before removing the running fade
        setOpacity(target)
        let id = fadeID
        guard let layer = view.layer else { done?(); return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = target
        anim.duration = duration
        anim.timingFunction = timing
        CATransaction.begin()
        CATransaction.setCompletionBlock { [self] in
            guard self.fadeID == id else { return }
            done?()
        }
        layer.add(anim, forKey: "fade")
        CATransaction.commit()
    }
}

// MARK: - Controller

final class Controller: NSObject, NSMenuDelegate {
    /// The global mouse watcher makes this app's own menu stutter on hover, so it's off while the menu is open.
    func startMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.mouseMoved()
        }
    }

    func stopMouseMonitor() {
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        mouseMonitor = nil
    }

    func menuWillOpen(_ menu: NSMenu) { stopMouseMonitor() }

    func menuDidClose(_ menu: NSMenu) {
        startMouseMonitor()
        mouseMoved() // catch up on where the cursor went while the menu was open
    }

    var overlays: [URL: Overlay] = [:]
    var timer: Timer?
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var enabled = true

    // Magnification: overlays hide while the cursor is over the Dock, and come back once icons stop moving.
    var hoverRect: NSRect? // Cocoa coordinates; Dock area plus room for magnified icons
    /// Which screen edge the Dock is on, from its frame (not the saved preference, which can be stale).
    enum Edge { case bottom, left, right }
    var edge: Edge = .bottom
    var hovering = false
    var settleTimer: Timer?
    var mouseMonitor: Any?

    // Change detection. The Dock sends no notifications for moves, resizes or badges, so a cheap
    // check runs twice a second and a full read only happens when something changed.
    var lastSignature: String?
    var lastFullRead = Date.distantPast
    var elements: [URL: AXUIElement] = [:] // Dock items of dimmed apps, for badge checks
    var axObserver: AXObserver?
    var observedPID: pid_t = 0
    var pendingRefresh: DispatchWorkItem?
    static let backstopInterval: TimeInterval = 5

    func start() {
        statusItem.button?.image = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "ShowHidden")
        buildMenu()

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            nc.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        startMouseMonitor()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.1 // lets macOS group wake-ups
        if logging {
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                guard let self else { return }
                log("status mouseEvents=\(self.mouseEventCount) hovering=\(self.hovering) settling=\(self.settleTimer != nil) "
                    + "magnifies=\(Settings.magnifies) hoverRect=\(String(describing: self.hoverRect)) mouse=\(NSEvent.mouseLocation)")
                self.mouseEventCount = 0
            }
        }
        observeDock()
        refresh()
    }

    /// Twice a second: a cheap check, with a full read only when the Dock's frame or item count changed,
    /// or every few seconds as a backstop (e.g. icons reordered with magnification off).
    func tick() {
        if DockAX.dockPID != observedPID { DockAX.invalidate(); observeDock(); return refresh() }
        guard enabled, !hovering, settleTimer == nil else { return }
        let anyHidden = NSWorkspace.shared.runningApplications.contains { $0.isHidden }
        guard anyHidden else { return overlays.isEmpty ? () : refresh() }
        if DockAX.signature() != lastSignature || Date().timeIntervalSince(lastFullRead) > Self.backstopInterval {
            return refresh()
        }
        // Badges change without notice: read just the dimmed apps' badges.
        for (url, el) in elements {
            overlays[url]?.setBadge(DockAX.badge(el))
        }
    }

    /// Listen for the Dock's own notifications: items added or removed, and the cursor moving
    /// over items (which covers reordering). Each schedules one full read.
    func observeDock() {
        if let old = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(old), .defaultMode)
            axObserver = nil
        }
        guard let pid = DockAX.dockPID, let list = DockAX.list() else { observedPID = 0; return }
        observedPID = pid
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<Controller>.fromOpaque(refcon).takeUnretainedValue().scheduleRefresh()
        }
        var observer: AXObserver?
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXCreatedNotification, kAXUIElementDestroyedNotification, kAXSelectedChildrenChangedNotification] {
            AXObserverAddNotification(observer, list, name as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = observer
    }

    /// Coalesce bursts of notifications into one full read.
    func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    var mouseEventCount = 0 // for the debug log

    func mouseMoved() {
        mouseEventCount += 1
        let over = hoverRect?.contains(NSEvent.mouseLocation) ?? false
        guard over != hovering else { return }
        log("hover \(over) mouse=\(NSEvent.mouseLocation) rect=\(String(describing: hoverRect))")
        hovering = over
        settleTimer?.invalidate()
        settleTimer = nil
        if over {
            for o in overlays.values { o.hide() }
            followIconsDuringFade()
        } else {
            waitForDockToSettle()
        }
    }

    /// Magnification starts moving icons as the fade-out begins. Keep overlays on their icons
    /// until the fade ends, so they don't visibly slide out of place.
    func followIconsDuringFade() {
        guard let primary = NSScreen.screens.first else { return }
        let started = Date()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self, self.hovering, Date().timeIntervalSince(started) < Overlay.fadeOut + 0.05 else {
                t.invalidate()
                if self?.hovering == true { self?.settleTimer = nil }
                return
            }
            let (list, items) = DockAX.appItems()
            guard let list else { return }
            for item in items {
                self.overlays[item.url]?.place(self.iconRect(for: item.frame, list: list, primaryHeight: primary.frame.height))
            }
        }
    }

    /// After the cursor leaves, the Dock animates back from magnification. Show overlays once
    /// item frames are unchanged for a few frames in a row (or after a 1 s fallback).
    func waitForDockToSettle() {
        var last: [CGRect] = []
        var stableCount = 0
        let started = Date()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            let frames = DockAX.appItems().items.map(\.frame)
            stableCount = frames == last ? stableCount + 1 : 0
            last = frames
            if stableCount >= 2 || Date().timeIntervalSince(started) > 1 {
                t.invalidate()
                self.settleTimer = nil
                self.refresh()
            }
        }
    }

    /// Extra margin outside the Dock where fading starts, so the fade is mostly done before
    /// magnification starts moving icons (a fast cursor can otherwise catch overlays out of place).
    static let approachMargin: CGFloat = 35

    /// The Dock's unmagnified frame, grown toward the screen centre by the extra size of magnified icons
    /// plus the approach margin.
    func makeHoverRect(list: CGRect, primaryHeight: CGFloat) -> NSRect {
        var r = NSRect(x: list.minX, y: primaryHeight - list.maxY, width: list.width, height: list.height)
        let grow = max(Settings.largeSize - Settings.tileSize, 0) + Self.approachMargin
        switch edge {
        case .left: r.size.width += grow
        case .right: r.origin.x -= grow; r.size.width += grow
        case .bottom: r.size.height += grow
        }
        // The Dock floats a few points off the screen edge, but the cursor in that gap still
        // magnifies it. Extend the area to the screen edge on the Dock's side.
        let centre = NSPoint(x: r.midX, y: r.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(centre) })?.frame {
            switch edge {
            case .left: r.size.width += r.minX - screen.minX; r.origin.x = screen.minX
            case .right: r.size.width = screen.maxX - r.minX
            case .bottom: r.size.height += r.minY - screen.minY; r.origin.y = screen.minY
            }
        }
        return r
    }

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        let toggle = NSMenuItem(title: "Dim Hidden Apps", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = enabled ? .on : .off
        menu.addItem(toggle)
        menu.addItem(.separator())
        for pct in [30, 40, 50, 60, 70] {
            let item = NSMenuItem(title: "Dim \(pct)%", action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = pct
            item.state = Int((Settings.opacity * 100).rounded()) == pct ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for (name, white) in [("Tint: Dark", 0.15), ("Tint: Mid Grey", 0.36), ("Tint: Light", 0.9)] {
            let item = NSMenuItem(title: name, action: #selector(setTint(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(white * 100)
            item.state = Int((Settings.tintWhite * 100).rounded()) == item.tag ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit ShowHidden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc func toggleEnabled() { enabled.toggle(); buildMenu(); refresh() }
    @objc func setOpacity(_ sender: NSMenuItem) { Settings.opacity = CGFloat(sender.tag) / 100; buildMenu(); refresh() }

    @objc func setTint(_ sender: NSMenuItem) { Settings.tintWhite = CGFloat(sender.tag) / 100; buildMenu(); refresh() }

    /// Dock background, roughly. The overlay blends the icon toward it, like the old translucent look.
    /// The Dock's colour follows the wallpaper, not light/dark mode, so it's a manual setting for now.
    func tint() -> NSColor {
        NSColor(white: Settings.tintWhite, alpha: Settings.opacity)
    }

    @objc func refresh() {
        let hidden: Set<URL> = enabled
            ? Set(NSWorkspace.shared.runningApplications.filter(\.isHidden).compactMap { $0.bundleURL?.standardizedFileURL })
            : []
        guard !hidden.isEmpty, let primary = NSScreen.screens.first else { return removeAll() }
        // While hovering or settling, overlays stay hidden; positions are in flux.
        guard !hovering, settleTimer == nil else { return }

        pendingRefresh?.cancel()
        lastSignature = DockAX.signature()
        lastFullRead = Date()
        let (list, items) = DockAX.appItems()
        elements = Dictionary(items.filter { hidden.contains($0.url) }.map { ($0.url, $0.element) }, uniquingKeysWith: { a, _ in a })
        if let list { edge = Self.edge(of: list, primary: primary.frame) }
        // Hide-on-hover is only needed when magnification moves icons around.
        hoverRect = list.flatMap { Settings.magnifies ? makeHoverRect(list: $0, primaryHeight: primary.frame.height) : nil }
        // Dock auto-hidden or off-screen: hide overlays.
        let primaryAX = CGRect(origin: .zero, size: primary.frame.size)
        let allScreensAX = NSScreen.screens.reduce(CGRect.null) { acc, s in
            acc.union(CGRect(x: s.frame.minX, y: primary.frame.maxY - s.frame.maxY,
                             width: s.frame.width, height: s.frame.height))
        }
        guard let list, allScreensAX.intersection(list).height >= list.height * 0.9 || primaryAX.contains(list) else {
            return removeAll()
        }

        let tint = tint()
        var seen = Set<URL>()
        for item in items where hidden.contains(item.url) {
            seen.insert(item.url)
            let overlay = overlays[item.url] ?? Overlay(url: item.url)
            overlays[item.url] = overlay
            overlay.update(frame: iconRect(for: item.frame, list: list, primaryHeight: primary.frame.height), tint: tint, badge: item.badge)
        }
        for (url, overlay) in overlays where !seen.contains(url) {
            overlays[url] = nil
            overlay.hide()
        }
    }

    /// A wide Dock list is at the bottom; a tall one is on the side nearer its centre.
    static func edge(of list: CGRect, primary: NSRect) -> Edge {
        guard list.height > list.width else { return .bottom }
        return list.midX < primary.midX ? .left : .right
    }

    /// Across the Dock, an icon's centre sits this far from the Dock list's centre, toward the screen edge.
    /// Measured on macOS 27 at the bottom, left and right, at 29–64 pt icons. (Item frames can't be used:
    /// on the right they're offset from the icons.)
    static let acrossOffset: CGFloat = 5

    /// The icon is a square. Along the Dock, it's centred in its item; the item is the icon plus
    /// spacing, in a tilesize : tilesize + 4 ratio that holds when the Dock shrinks to fit the screen.
    /// Inputs are AX (top-left origin); the result is Cocoa (bottom-left origin).
    func iconRect(for f: CGRect, list: CGRect, primaryHeight: CGFloat) -> NSRect {
        let along = edge == .bottom ? f.width : f.height
        let side = along * Settings.tileSize / (Settings.tileSize + 4)
        var x: CGFloat, yTop: CGFloat
        switch edge {
        case .bottom: x = f.midX - side / 2; yTop = list.midY + Self.acrossOffset - side / 2
        case .right: x = list.midX + Self.acrossOffset - side / 2; yTop = f.midY - side / 2
        case .left: x = list.midX - Self.acrossOffset - side / 2; yTop = f.midY - side / 2
        }
        // The Dock snaps each icon's origin to whole points, even when item frames are fractional.
        x = x.rounded(); yTop = yTop.rounded()
        return NSRect(x: x, y: primaryHeight - yTop - side, width: side, height: side)
    }

    func removeAll() {
        for o in overlays.values { o.hide() }
        overlays.removeAll()
        elements.removeAll()
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
    print("ShowHidden needs Accessibility permission. Grant it, then relaunch.")
    exit(1)
}

let controller = Controller()
controller.start()
app.run()
