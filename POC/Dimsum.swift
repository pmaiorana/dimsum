// dimsum: dim hidden apps' Dock icons with click-through overlays.
// Build: swiftc -O POC/Dimsum.swift -o POC/dimsum
// Run:   POC/dimsum   (the launching terminal needs Accessibility permission)
import AppKit
import ApplicationServices
import ScreenCaptureKit
import ServiceManagement
import Sparkle
import SwiftUI

// MARK: - Dock accessibility

/// An app's Dock item. Two running copies of one app have two items with the same URL.
struct ItemID: Hashable {
    let url: URL
    let copy: Int
}

struct DockIcon {
    let element: AXUIElement
    let id: ItemID
    var url: URL { id.url }
    let frame: CGRect // AX coordinates: origin top-left of the primary screen
    let badge: String? // Badge text, e.g. "3"
}

/// Reads the Dock through Accessibility. Each call is a round trip to the Dock process,
/// so reads are batched and the list element is cached.
enum DockAX {
    private static var cachedPID: pid_t?
    private static var cachedList: AXUIElement?

    /// Cached until the Dock stops answering or `recheckPID` sees a new one.
    static var dockPID: pid_t? {
        if cachedPID == nil { cachedPID = lookUpPID() }
        return cachedPID
    }

    private static func lookUpPID() -> pid_t? {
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
        if let cachedList { return cachedList }
        guard let pid = dockPID else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let found = (attr(app, kAXChildrenAttribute) as? [AXUIElement])?
            .first { attr($0, kAXRoleAttribute) as? String == "AXList" }
        cachedList = found
        return found
    }

    static func invalidate() { cachedList = nil; cachedPID = nil }

    /// Notice a restarted Dock even when nothing has read from it.
    static func recheckPID() {
        let pid = lookUpPID()
        if pid != cachedPID { cachedPID = pid; cachedList = nil }
    }

    /// Cheap check for layout changes: the list's frame and item count (two round trips).
    static func signature() -> String? {
        guard let list = list(), let f = frame(list) else { invalidate(); return nil }
        var count: CFIndex = 0
        AXUIElementGetAttributeValueCount(list, kAXChildrenAttribute as CFString, &count)
        return "\(f) \(count)"
    }

    /// Does the Dock hold any minimized windows?
    static func hasMinimizedItems() -> Bool {
        guard let list = list() else { return false }
        return (attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains {
            attr($0, kAXSubroleAttribute) as? String == "AXMinimizedWindowDockItem"
        }
    }

    static func position(_ el: AXUIElement) -> CGPoint? { point(attr(el, kAXPositionAttribute)) }

    static func point(_ v: AnyObject?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    /// App items in the Dock, the Dock list's own frame, and whether it holds minimized windows or a Handoff icon,
    /// which can make it slide without notice. `others` is the frames of everything else: folders, minimized
    /// windows, the Trash and separators. One round trip per item.
    static func appItems() -> (list: CGRect?, items: [DockIcon], others: [CGRect], canSlide: Bool) {
        guard let list = list(), let listFrame = frame(list) else { invalidate(); return (nil, [], [], false) }
        let names = [kAXSubroleAttribute, kAXURLAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXStatusLabel"]
        var copies: [URL: Int] = [:]
        var canSlide = false
        var others: [CGRect] = []
        let items = (attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { el -> DockIcon? in
            guard let v = values(el, names) else { return nil }
            if ["AXMinimizedWindowDockItem", "AXHandoffDockItem"].contains(v[0] as? String) { canSlide = true }
            guard let f = frame(position: v[2], size: v[3]) else { return nil }
            guard v[0] as? String == "AXApplicationDockItem", let url = (v[1] as? URL)?.standardizedFileURL else {
                others.append(f)
                return nil
            }
            let badge = (v[4] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let copy = copies[url, default: 0]
            copies[url] = copy + 1
            return DockIcon(element: el, id: ItemID(url: url, copy: copy), frame: f, badge: badge)
        }
        return (listFrame, items, others, canSlide)
    }
}

/// Debug log to stderr (unbuffered), only when DIMSUM_LOG is set. Set it to a file's path to add to that file
/// instead, for a build that's left running.
let logFile: String? = ProcessInfo.processInfo.environment["DIMSUM_LOG"].flatMap { $0.hasPrefix("/") ? $0 : nil }
let logging: Bool = {
    guard ProcessInfo.processInfo.environment["DIMSUM_LOG"] != nil else { return false }
    if let logFile { freopen(logFile, "a", stderr); setvbuf(stderr, nil, _IONBF, 0) }
    return true
}()
let logClock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss.SSS "
    return f
}()
func log(_ s: @autoclosure () -> String) {
    guard logging else { return }
    fputs(logClock.string(from: Date()) + s() + "\n", stderr)
}

/// DIMSUM_NO_PERMISSION=dock,screen acts as if these are missing and asks macOS for nothing, for testing setup.
enum Permissions {
    static let pretendMissing = Set((ProcessInfo.processInfo.environment["DIMSUM_NO_PERMISSION"] ?? "").split(separator: ",").map(String.init))
    static var dock: Bool { !pretendMissing.contains("dock") && AXIsProcessTrusted() }
}

// MARK: - Settings

enum Settings {
    /// Opacity and tint are kept separately for light and dark mode; these read and write the current one.
    static var opacity: CGFloat {
        get { perMode("opacity") ?? 0.5 }
        set { setPerMode("opacity", newValue) }
    }
    /// Grey level of the tint (0 = black, 1 = white). Should match the Dock background.
    static var tintWhite: CGFloat {
        get { perMode("tintWhite") ?? 0.36 }
        set { setPerMode("tintWhite", newValue) }
    }

    private static func modeKey(_ key: String) -> String {
        key + (NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? ".dark" : ".light")
    }
    /// Falls back to the single value that versions up to 1.0.3 saved for both modes.
    private static func perMode(_ key: String) -> CGFloat? {
        (UserDefaults.standard.object(forKey: modeKey(key)) ?? UserDefaults.standard.object(forKey: key)) as? CGFloat
    }
    private static func setPerMode(_ key: String, _ value: CGFloat) {
        UserDefaults.standard.set(value, forKey: modeKey(key))
    }

    /// Translucent icons: overlays show the Dock's own background instead of a flat tint. It needs Screen
    /// Recording permission; without it the tint is used.
    static var translucent: Bool {
        get { UserDefaults.standard.object(forKey: "translucent") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "translucent") }
    }

    /// The icon size set in the Dock's settings. A crowded Dock draws them smaller.
    static var tileSize: CGFloat { dock("tilesize") as? CGFloat ?? 48 }
    static var magnifies: Bool { dock("magnification") as? Bool ?? false }
    static var autohides: Bool { dock("autohide") as? Bool ?? false }
    static var largeSize: CGFloat { dock("largesize") as? CGFloat ?? 128 }
    /// "Minimize windows into application icon": minimized windows get no Dock tiles of their own.
    static var minimizesIntoApp: Bool { dock("minimize-to-application") as? Bool ?? false }

    private static func dock(_ key: String) -> Any? {
        UserDefaults(suiteName: "com.apple.dock")?.object(forKey: key)
    }
}

// MARK: - Overlay

/// A picture of the Dock with its icons painted out: what you'd see through a translucent icon.
///
/// An overlay that draws this over an icon at 50% gives exactly what a 50% opaque icon would look like. Where
/// there is no icon it draws what's already there, which changes nothing. So its shape doesn't have to match the
/// icon's edge or its badge, only cover them.
struct Plate {
    let image: CGImage
    let frame: NSRect // Cocoa screen coordinates

    /// Fills each icon's part of the picture from the clear gaps on either side of it. The Dock's background is
    /// blurred, so it changes little over that distance.
    /// - Parameters:
    ///   - spans: for each Dock item in order, where it is along the Dock (it ends in the middle of the gap to the
    ///     next one) and the pixel rows its icon and badge cover (columns, on a vertical Dock). In pixels from the
    ///     picture's top left. Magnified icons cover more rows.
    static func paintingOutIcons(in shot: CGImage, spans: [(along: Range<Int>, across: Range<Int>)], vertical: Bool) -> CGImage? {
        let width = shot.width, height = shot.height, bytesPerRow = width * 4
        guard let space = shot.colorSpace, space.model == .rgb,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(shot, in: CGRect(x: 0, y: 0, width: width, height: height))
        let px = data.assumingMemoryBound(to: UInt8.self)
        let length = vertical ? height : width
        let alongStep = vertical ? bytesPerRow : 4, acrossStep = vertical ? 4 : bytesPerRow
        let spans = spans.filter { $0.along.lowerBound >= 1 && $0.along.upperBound < length - 1 && !$0.along.isEmpty }
        guard let last = spans.last else { return nil }
        for row in 0..<(vertical ? width : height) where spans.contains(where: { $0.across.contains(row) }) {
            let line = px + row * acrossStep
            for channel in 0..<3 {
                // All read before any is filled in.
                func read(_ g: Int) -> Float {
                    (Float(line[(g - 1) * alongStep + channel]) + Float(line[g * alongStep + channel])
                        + Float(line[(g + 1) * alongStep + channel])) / 3
                }
                let gaps = spans.map { read($0.along.lowerBound) } + [read(last.along.upperBound)]
                // The median of three gaps drops one that a badge's shadow or an odd-shaped icon reaches into.
                let clear = gaps.indices.map { i in
                    i == 0 || i == gaps.count - 1 ? gaps[i] : [gaps[i - 1], gaps[i], gaps[i + 1]].sorted()[1]
                }
                for (i, span) in spans.enumerated() where span.across.contains(row) {
                    let step = (clear[i + 1] - clear[i]) / Float(span.along.count)
                    for at in span.along {
                        let value = clear[i] + step * Float(at - span.along.lowerBound)
                        line[at * alongStep + channel] = UInt8(max(0, min(255, value.rounded())))
                    }
                }
            }
        }
        return ctx.makeImage()
    }
}

/// Takes the pictures that `Plate`s are made from. Each one lights macOS's screen recording dot in the menu bar for
/// several seconds, so this takes single shots, only when something behind the Dock has changed.
enum DockCamera {
    static var allowed: Bool { !Permissions.pretendMissing.contains("screen") && CGPreflightScreenCaptureAccess() }

    /// A shot of part of the screen, exactly as it looks, in Cocoa coordinates. Calls back on the main queue.
    ///
    /// It includes dimsum's own overlays. Leaving them out takes an `SCContentFilter`, and with one of those the
    /// shadows that windows cast on the Dock are missing, which left a pale halo around each icon (measured on
    /// macOS 27.3). `Plate` only reads the gaps between icons, which the overlays don't cover.
    static func shoot(_ frame: NSRect, done: @escaping (CGImage?) -> Void) {
        guard let primary = NSScreen.screens.first else { return done(nil) }
        let rect = CGRect(x: frame.minX, y: primary.frame.height - frame.maxY, width: frame.width, height: frame.height)
        SCScreenshotManager.captureImage(in: rect) { image, error in
            if let error { log("shot failed: \(error)") }
            DispatchQueue.main.async { done(image) }
        }
    }
}

final class OverlayView: NSView {
    var icon: NSImage?
    var iconKey = "" // identifies the icon among cached masks
    var tint: NSColor = .black
    var badge: String?
    /// Where the icon sits inside the view. Not the full bounds: windows snap to whole points,
    /// so the window is rounded outward and the icon is drawn at its exact fractional spot.
    var iconRect: NSRect = .zero

    /// While the Dock magnifies, the icon is shown by this layer instead: a picture drawn once at full
    /// size, which can be moved and resized every frame without redrawing.
    private var live: CALayer?
    private var livePixels = 0

    private func livePicture() -> CGImage? {
        let pixels = livePixels
        guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let all = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        paint(icon: all, bounds: all)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    func beginLive(side: CGFloat, scale: CGFloat) {
        guard live == nil, glass == nil else { return }
        livePixels = Int((side * scale).rounded(.up))
        guard let picture = livePicture() else { return }
        let new = CALayer()
        new.contents = picture
        new.minificationFilter = .trilinear
        new.frame = iconRect
        layer?.addSublayer(new)
        live = new
        needsDisplay = true // clears the normal drawing
    }

    private func redrawLive() {
        guard let live else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        live.contents = livePicture()
        CATransaction.commit()
    }

    /// `frame` is in the superview's coordinates.
    func placeLive(_ rect: NSRect) {
        live?.frame = rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    func endLive() {
        guard let live else { return }
        live.removeFromSuperlayer()
        self.live = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if live == nil, glass == nil { paint(icon: iconRect, bounds: bounds) }
    }

    // MARK: Translucent

    /// Shows the part of the plate that's behind the icon, through a soft mask a little larger than the icon.
    private var glass: CALayer?
    private let glassMask = CALayer()
    private var plate: Plate?
    private var maskPixels = 0
    /// How far an auto-hiding Dock has slid out from where the plate's picture shows it. The background slides too.
    static var slide = CGVector.zero
    /// While the Dock is followed the mask is wider: see `spread`.
    var isFollowing = false { didSet { if isFollowing != oldValue { updateMask() } } }
    /// Drawing one takes many passes, and an auto-hiding Dock needs them each time it comes out.
    private static let masks = NSCache<NSString, CGImage>()

    /// The mask's margin around the icon's square, as a part of the icon's size. Room for `spread` and its soft edge.
    static let margin: CGFloat = 0.12
    /// How far the mask reaches past the icon, as a part of the icon's size. While following, the dimming can be a
    /// frame behind a moving icon, and a wide edge hides it. (The clear space between two icons is about 0.2.) At
    /// rest there's nothing to hide, and a wide edge would show as a faint outline, where it covers the icon's shadow.
    private var spread: CGFloat { isFollowing ? 0.065 : 0.03 }

    /// nil goes back to the tint.
    func setPlate(_ new: Plate?, strength: CGFloat, pixels: Int) {
        guard let new else {
            guard glass != nil else { return }
            glass?.removeFromSuperlayer()
            glass = nil
            plate = nil
            maskPixels = 0 // out of date by the next time it's used
            needsDisplay = true
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let layer = glass ?? CALayer()
        if glass == nil {
            endLive()
            layer.mask = glassMask
            glassMask.minificationFilter = .trilinear
            self.layer?.addSublayer(layer)
            glass = layer
            needsDisplay = true // clears the tint
        }
        layer.opacity = Float(strength)
        if plate?.image !== new.image {
            // The background changed: blend to the new one, but only if an old one was showing.
            if plate != nil {
                let blend = CATransition()
                blend.duration = 0.25
                layer.add(blend, forKey: "plate")
            }
            layer.contents = new.image
        }
        plate = new
        if maskPixels != pixels {
            maskPixels = pixels
            updateMask()
        }
    }

    /// Draws the mask, or takes it from the ones already drawn.
    private func updateMask() {
        guard glass != nil else { return }
        let key = "\(iconKey) \(badge ?? "") \(maskPixels) \(spread)" as NSString
        let picture = Self.masks.object(forKey: key) ?? maskPicture(pixels: maskPixels)
        if let picture { Self.masks.setObject(picture, forKey: key) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glassMask.contents = picture
        CATransaction.commit()
    }

    /// `icon` is in the superview's coordinates. Only layer geometry changes, so this can run every frame.
    func placeGlass(_ icon: NSRect) {
        guard let glass, let plate else { return }
        let region = icon.insetBy(dx: -icon.width * Self.margin, dy: -icon.height * Self.margin)
        glass.frame = region.offsetBy(dx: -frame.minX, dy: -frame.minY)
        glassMask.frame = glass.bounds
        let onScreen = region.offsetBy(dx: OverlayStrip.shared.origin.x - Self.slide.dx, dy: OverlayStrip.shared.origin.y - Self.slide.dy)
        glass.contentsRect = CGRect(x: (onScreen.minX - plate.frame.minX) / plate.frame.width,
                                    y: (onScreen.minY - plate.frame.minY) / plate.frame.height,
                                    width: region.width / plate.frame.width, height: region.height / plate.frame.height)
    }

    /// The icon and badge, spread outward and softened.
    private func maskPicture(pixels: Int) -> CGImage? {
        guard let icon, pixels > 0,
              let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixels) / (1 + 2 * Self.margin)
        let square = NSRect(x: side * Self.margin, y: side * Self.margin, width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        func shape(_ rect: NSRect) {
            icon.draw(in: rect)
            if let badge { NSColor.black.setFill(); badgePath(for: badge, on: rect).fill() }
        }
        // Rings of copies. Each is partly clear, so they add up to solid near the icon and fade out past it.
        for (reach, alpha) in [(1.0, 0.35), (0.8, 0.5), (0.55, 1.0), (0.25, 1.0)] {
            ctx.setAlpha(alpha)
            for i in 0..<24 {
                let angle = CGFloat(i) / 24 * 2 * .pi, r = side * spread * reach
                // Less spread below, where the running-app dot is.
                let dy = sin(angle) * r
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                shape(square.offsetBy(dx: cos(angle) * r, dy: dy < 0 ? dy * 0.5 : dy))
                ctx.endTransparencyLayer()
            }
        }
        ctx.setAlpha(1)
        shape(square)
        return ctx.makeImage()
    }

    /// The badge changed: draw whichever picture is in use again.
    func badgeChanged() {
        needsDisplay = true
        redrawLive()
        updateMask()
    }

    private func paint(icon iconRect: NSRect, bounds: NSRect) {
        guard let icon, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Icon shape (plus badge) as a mask, filled with the tint colour.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: iconRect)
        if let badge { NSColor.black.setFill(); badgePath(for: badge, on: iconRect).fill() }
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(tint.cgColor)
        ctx.fill(bounds)
        ctx.endTransparencyLayer()
    }

    /// The Dock's badge: a circle 0.38× the icon size, flush with the top-right corner of the icon's square.
    /// Longer text widens it to the left. (Measured on macOS 27.3 with one, two and three digits.)
    func badgePath(for text: String, on iconRect: NSRect) -> NSBezierPath {
        let d = iconRect.width * 0.38
        let font = NSFont.systemFont(ofSize: d * 0.514, weight: .medium)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
        let w = max(d, textWidth + d * 0.235)
        let r = NSRect(x: iconRect.maxX - w, y: iconRect.maxY - d, width: w, height: d)
        return NSBezierPath(roundedRect: r, xRadius: d / 2, yRadius: d / 2)
    }
}

/// The one window all overlays are drawn in: a click-through strip along the Dock's screen edge.
/// It stays put and the overlays move inside it. Mission Control animates every window move, so
/// with a window per icon the dimming slid into place behind the icons.
final class OverlayStrip {
    static let shared = OverlayStrip()
    private let panel: NSPanel
    private let container = NSView()
    var origin: NSPoint { panel.frame.origin }
    var frame: NSRect { panel.frame }

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        container.wantsLayer = true
        panel.contentView = container
    }

    /// Only changes when the Dock changes screen, edge or size settings.
    func setFrame(_ frame: NSRect) {
        if panel.frame != frame { panel.setFrame(frame, display: false) }
    }

    /// Works even while Show Desktop animates, when macOS shows no changes to what's inside the window.
    func setTransparent(_ on: Bool) { panel.alphaValue = on ? 0 : 1 }

    func add(_ view: NSView) {
        container.addSubview(view)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// The window is on screen only while it has something to show.
    func remove(_ view: NSView) {
        view.removeFromSuperview()
        if container.subviews.isEmpty { panel.orderOut(nil) }
    }
}

/// Notices Show Desktop animating, in or out. macOS sends no notice of it, but it pushes ordinary windows
/// aside, so this is an invisible 1-point window to be pushed. (Set up this way it moves within ~25 ms of
/// Show Desktop starting and not at all for Mission Control; measured on macOS 27.3.)
final class ShowDesktopDetector {
    private let panel: NSPanel
    private var last: CGPoint?
    private var lastRead = 0.0
    private var lastMove = 0.0

    init() {
        let screen = NSScreen.screens.first?.frame ?? .zero
        panel = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY, width: 1, height: 1),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.alphaValue = 0
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle] // not .stationary: it has to be pushed
        panel.orderFrontRegardless()
    }

    /// Call often: it compares positions between calls. The last steps of the animation are up to 50 ms apart.
    func isAnimating() -> Bool {
        let now = CACurrentMediaTime()
        if now - lastRead > 0.006 {
            let position = read()
            // A position from long ago says nothing about whether it's moving now.
            if let last, let position, position != last, now - lastRead < 0.05 { lastMove = now }
            last = position
            lastRead = now
        }
        return now - lastMove < 0.1
    }

    /// Asks the window server, since AppKit doesn't know the window was pushed.
    private func read() -> CGPoint? {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(panel.windowNumber)) as? [[String: Any]]
        guard let bounds = info?.first?[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"] else { return nil }
        return CGPoint(x: x, y: y)
    }
}

final class Overlay {
    let view = OverlayView()
    let url: URL

    init(url: URL) {
        self.url = url
        // Fades run on the view's layer with Core Animation, not on the window's alpha: AppKit's window
        // fade mishandles being interrupted (a reversed fade could later finish instantly).
        view.wantsLayer = true
        (view.icon, view.iconKey) = Self.icon(for: url)
    }

    /// Kept for ten minutes, so that the masks drawn from an icon can be used again. (An app update can change it.)
    private static var icons: [URL: (icon: NSImage, loaded: Date)] = [:]
    private static func icon(for url: URL) -> (NSImage, String) {
        icons = icons.filter { $0.value.loaded.timeIntervalSinceNow > -600 }
        let entry = icons[url] ?? (NSWorkspace.shared.icon(forFile: url.path), Date())
        icons[url] = entry
        return (entry.icon, "\(url.path) \(entry.loaded.timeIntervalSince1970)")
    }

    /// Switches to a new plate while the Dock is followed.
    func adopt(_ plate: Plate, scale: CGFloat) {
        view.setPlate(plate, strength: Settings.opacity, pixels: Self.maskPixels(scale: scale))
        guard let liveFrame else { return }
        let origin = OverlayStrip.shared.origin
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.placeGlass(liveFrame.offsetBy(dx: -origin.x, dy: -origin.y))
        CATransaction.commit()
    }

    private static func maskPixels(scale: CGFloat) -> Int {
        Int((max(Settings.largeSize, Settings.tileSize) * scale * (1 + 2 * OverlayView.margin)).rounded(.up))
    }

    func update(frame: NSRect, tint: NSColor, badge: String?, plate: Plate?, scale: CGFloat, instant: Bool = false) {
        setBadge(badge)
        view.setPlate(plate, strength: Settings.opacity, pixels: Self.maskPixels(scale: scale))
        place(frame)
        if view.tint != tint { view.tint = tint; view.needsDisplay = true }
        show(instant: instant)
    }

    private var visible: Bool { view.superview != nil }

    /// Move the overlay to an icon frame (Cocoa screen coordinates) without changing visibility.
    func place(_ iconFrame: NSRect) {
        let origin = OverlayStrip.shared.origin
        let frame = iconFrame.offsetBy(dx: -origin.x, dy: -origin.y)
        let x = frame.minX.rounded(.down), y = frame.minY.rounded(.down)
        let outer = NSRect(x: x, y: y, width: (frame.maxX - x).rounded(.up), height: (frame.maxY - y).rounded(.up))
        let inner = frame.offsetBy(dx: -outer.minX, dy: -outer.minY)
        // Dimming that's showing and jumps was in the wrong place until now.
        if shown, abs(view.frame.minX - outer.minX) > 1 || abs(view.frame.minY - outer.minY) > 1 {
            log("jump \(url.lastPathComponent): \(view.frame.origin) -> \(outer.origin)")
        }
        if view.frame != outer { view.frame = outer }
        if view.iconRect != inner { view.iconRect = inner; view.needsDisplay = true }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.placeGlass(iconFrame.offsetBy(dx: -origin.x, dy: -origin.y))
        CATransaction.commit()
    }

    func beginLive(side: CGFloat, scale: CGFloat) { view.isFollowing = true; view.beginLive(side: side, scale: scale) }
    func endLive() { view.isFollowing = false; view.endLive(); liveFrame = nil }

    private var liveFrame: NSRect?

    /// Like `place`, for every frame while the Dock magnifies. Returns whether it moved visibly.
    @discardableResult func placeLive(_ iconFrame: NSRect) -> Bool {
        let old = liveFrame ?? view.iconRect.offsetBy(dx: view.frame.minX + OverlayStrip.shared.origin.x,
                                                      dy: view.frame.minY + OverlayStrip.shared.origin.y)
        liveFrame = iconFrame
        let origin = OverlayStrip.shared.origin
        view.placeLive(iconFrame.offsetBy(dx: -origin.x, dy: -origin.y))
        view.placeGlass(iconFrame.offsetBy(dx: -origin.x, dy: -origin.y))
        return abs(old.minX - iconFrame.minX) > 0.5 || abs(old.maxX - iconFrame.maxX) > 0.5
            || abs(old.minY - iconFrame.minY) > 0.5 || abs(old.maxY - iconFrame.maxY) > 0.5
    }

    // DIMSUM_FADE_IN / DIMSUM_FADE_OUT override the fade lengths in seconds, for testing.
    static let fadeIn: TimeInterval = ProcessInfo.processInfo.environment["DIMSUM_FADE_IN"].flatMap(Double.init) ?? 0.16
    static let fadeOut: TimeInterval = ProcessInfo.processInfo.environment["DIMSUM_FADE_OUT"].flatMap(Double.init) ?? 0.16
    private var shown = false
    var isShown: Bool { shown }
    private var fadeID = 0 // only the latest fade's completion counts

    /// What's on screen right now, including mid-fade.
    private var opacity: Float {
        guard let layer = view.layer else { return 0 }
        return layer.presentation()?.opacity ?? layer.opacity
    }

    /// `instant`: full strength at once, no fade (an app was just hidden).
    func show(instant: Bool = false) {
        guard !shown else { return }
        log("show \(view.frame.minX) visible=\(visible) opacity=\(opacity) instant=\(instant)")
        shown = true
        if instant {
            setOpacity(1)
            if !visible { OverlayStrip.shared.add(view) }
            return
        }
        if !visible {
            setOpacity(0)
            OverlayStrip.shared.add(view)
        }
        // Ease in-out: ease-out jumps a third of the way in the first frame and reads as instant.
        fade(to: 1, duration: Self.fadeIn, timing: CAMediaTimingFunction(name: .easeInEaseOut))
    }

    func setBadge(_ badge: String?) {
        guard view.badge != badge else { return }
        log("badge \(url.lastPathComponent): \(view.badge ?? "none") -> \(badge ?? "none")")
        view.badge = badge
        view.badgeChanged()
    }

    func hide(then done: (() -> Void)? = nil) {
        guard shown else { done?(); return }
        log("hide \(view.frame.minX) opacity=\(opacity)")
        shown = false
        // Strong capture: a removed overlay must live until its fade finishes.
        // Drop most of the dimming in the first few frames (so a misplaced overlay is faint),
        // then a soft tail so it still reads as a fade.
        fade(to: 0, duration: Self.fadeOut, timing: CAMediaTimingFunction(controlPoints: 0.05, 0.7, 0.35, 1)) { [self] in
            guard !self.shown else { return }
            OverlayStrip.shared.remove(self.view)
            done?()
        }
    }

    func hideNow() {
        shown = false
        setOpacity(0)
        OverlayStrip.shared.remove(view)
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

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// The global mouse watcher made this app's own menus stutter on hover, so it's off while dimsum
    /// is in front.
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

    /// While this app is in front the global monitor sees no events, so poll the cursor instead.
    /// A plain timer doesn't fire during pop-up menu tracking, so it can't make the menus stutter.
    var cursorPoll: Timer?

    /// The cursor only matters while something is dimmed and the Dock magnifies.
    var cursorNeeded = false

    /// In front means the app is active, with or without the settings window: an update alert counts too,
    /// and dimsum stays active for a while after its last window closes.
    func applicationDidBecomeActive(_ notification: Notification) { updateCursorWatch() }

    func applicationDidResignActive(_ notification: Notification) {
        updateCursorWatch()
        mouseMoved() // catch up on where the cursor went while dimsum was in front
    }

    func setCursorNeeded(_ needed: Bool) {
        guard needed != cursorNeeded else { return }
        log("cursor watch \(needed)")
        cursorNeeded = needed
        updateCursorWatch()
        if needed {
            mouseMoved() // the cursor may already be over the Dock
        } else if hovering {
            hovering = false
            settleTimer?.invalidate()
            settleTimer = nil
        }
        if !needed { stopFollowing() }
    }

    func updateCursorWatch() {
        let inFront = NSApp.isActive
        if cursorNeeded, !inFront { startMouseMonitor() } else { stopMouseMonitor() }
        cursorPoll?.invalidate()
        cursorPoll = nil
        if cursorNeeded, inFront {
            cursorPoll = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.mouseMoved() }
        }
    }

    /// Opening the app again while it's running shows the settings window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Open at login is on by default: register once, so turning it off later sticks.
        if !UserDefaults.standard.bool(forKey: "loginDefaultApplied") {
            UserDefaults.standard.set(true, forKey: "loginDefaultApplied")
            setLaunchAtLogin(true)
        }
        start()
        _ = updaterController // starts Sparkle's scheduled checks
        // Opened by the person: show settings. Started at login: stay in the background, unless
        // permission is missing and nothing can work until it's granted.
        if !launchedAtLogin() || !trusted { showSettings() }
        // macOS's own prompt also adds dimsum to the list in System Settings.
        if !trusted, Permissions.pretendMissing.isEmpty {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
    }

    // MARK: Accessibility permission

    var trusted = false
    var permissionTimer: Timer?

    /// Starts or stops dimming when permission is granted or removed. Checked every second while it's
    /// missing, so dimming starts soon after it's granted, and every 5 seconds otherwise.
    func checkPermission() {
        let now = Permissions.dock
        settingsModel.updateCanRecord()
        guard now != trusted || permissionTimer == nil else { return }
        log("accessibility permission \(now)")
        trusted = now
        settingsModel.trusted = now
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: now ? 5 : 1, repeats: true) { [weak self] _ in self?.checkPermission() }
        permissionTimer?.tolerance = now ? 1 : 0.2
        if now {
            DockAX.invalidate()
            observeDock()
            rescanHidden()
            lastHidden = hiddenURLs // apps already hidden fade in as usual
            // One request at a time: this one once the required permission is there.
            settingsModel.offerToRecord()
        }
        refresh()
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// The launch event says whether macOS opened the app as a login item.
    func launchedAtLogin() -> Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    /// The Dock icon and menus show only while the settings window is open.
    func windowWillClose(_ notification: Notification) {
        // Removing our own Dock icon makes the Dock resize, with no launch or quit event to say so.
        dockWillAnimate(reason: "settings closed")
        NSApp.setActivationPolicy(.accessory)
    }

    var overlays: [ItemID: Overlay] = [:] {
        didSet { if overlays.isEmpty != oldValue.isEmpty { watchBadges(!overlays.isEmpty) } }
    }
    var timer: Timer?
    var appearanceObservation: NSKeyValueObservation?
    var settingsWindow: NSWindow?
    var enabled = true

    // Magnification: overlays follow their icons while the cursor is over the Dock.
    var hoverRect: NSRect? // Cocoa coordinates; Dock area plus room for magnified icons
    var enterRect: NSRect? // Cocoa coordinates; unmagnified Dock area plus the approach margin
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
    var elements: [ItemID: AXUIElement] = [:] // Dock items of dimmed apps, for badge checks
    var positions: [ItemID: CGPoint] = [:] // where those items were at the last full read (AX coordinates)
    var axObserver: AXObserver?
    var observedPID: pid_t = 0
    var pendingRefresh: DispatchWorkItem?
    static let backstopInterval: TimeInterval = 5

    /// Hidden apps, kept up to date from hide, unhide, launch and quit notifications. Asking macOS
    /// is slow (a round trip per running process, ~15 ms in all), so that's only a backstop.
    var hiddenApps: Set<NSRunningApplication> = []
    var lastScan = Date.distantPast
    var hiddenURLs: Set<URL> { Set(hiddenApps.compactMap { $0.bundleURL?.standardizedFileURL }) }

    func rescanHidden() {
        lastScan = Date()
        hiddenApps = Set(NSWorkspace.shared.runningApplications.filter(\.isHidden))
    }

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appHid(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appUnhid(_:)), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        // The Dock starts animating when a launch begins, well before "did launch" arrives.
        for name in [NSWorkspace.willLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(self, selector: #selector(appLaunchedOrQuit(_:)), name: name, object: nil)
        }
        nc.addObserver(self, selector: #selector(appDidLaunch(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        // Entering full screen slides the Dock away.
        nc.addObserver(self, selector: #selector(refresh), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Light and dark mode have their own opacity and tint.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in self?.settingsModel.loadDimming() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.1 // lets macOS group wake-ups
        if logging {
            Timer.scheduledTimer(withTimeInterval: logFile == nil ? 2 : 60, repeats: true) { [weak self] _ in
                guard let self else { return }
                log("status mouseEvents=\(self.mouseEventCount) hovering=\(self.hovering) settling=\(self.settleTimer != nil) "
                    + "magnifies=\(Settings.magnifies) hoverRect=\(String(describing: self.hoverRect)) mouse=\(NSEvent.mouseLocation)")
                self.mouseEventCount = 0
            }
        }
        _ = showDesktop
        checkPermission() // connects to the Dock, now or once permission is granted
    }

    /// Twice a second: a cheap check, with a full read only when the Dock's frame or item count changed,
    /// or every few seconds as a backstop (e.g. icons reordered with magnification off).
    func tick() {
        guard trusted else { return }
        if DockAX.dockPID != observedPID {
            draggedOut = [] // every item went because the Dock restarted, not because of a drag
            DockAX.invalidate()
            observeDock()
            return refresh()
        }
        guard enabled, !hovering, !following, settleTimer == nil else { return }
        if Date().timeIntervalSince(lastScan) > Self.backstopInterval {
            DockAX.recheckPID() // a change is picked up on the next tick
            rescanHidden()
            if hiddenURLs != lastHidden { return refresh() }
        }
        guard !hiddenApps.isEmpty else { return overlays.isEmpty ? () : refresh() }
        updatePlate()
        if DockAX.signature() != lastSignature || Date().timeIntervalSince(lastFullRead) > Self.backstopInterval {
            return refresh()
        }
    }

    /// Badges change without notice, and a new one shows undimmed until it's noticed. So while anything is
    /// dimmed, read just the dimmed apps' badges 10 times a second.
    var badgeTimer: Timer?
    func watchBadges(_ on: Bool) {
        badgeTimer?.invalidate()
        badgeTimer = on ? Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.updateBadges() } : nil
        badgeTimer?.tolerance = 0.02
    }

    /// The same read gives each dimmed icon's position. The Dock can move with no other sign: its edge, size or
    /// screen changed, auto-hide was turned on, or a full-screen app took over. So an icon that moved, or stopped
    /// answering (the Dock restarted), is handled here unless the motion timer is already watching.
    ///
    /// A bouncing icon (launching, or asking for attention) moves too, alone. Its dimming is hidden until it lands.
    func updateBadges() {
        let watching = !hovering && !following && settleTimer == nil && !checkingHides
        var moved = false, lost = false // lost: needs a full read
        for (id, el) in elements {
            let v = DockAX.values(el, ["AXStatusLabel", kAXPositionAttribute])
            if DockAX.point(v?[1]) != nil {
                let badge = (v?[0] as? String).flatMap { $0.isEmpty ? nil : $0 }
                overlays[id]?.setBadge(resolvedBadge(url: id.url, reported: badge))
            } else {
                noteDragged(id.url) // its item is gone, which says nothing about its badge
            }
            guard watching, let old = positions[id] else { continue }
            guard let new = DockAX.point(v?[1]) else {
                log("watch: \(id.url.lastPathComponent) stopped answering")
                lost = true
                continue
            }
            if abs(new.x - old.x) > 1 || abs(new.y - old.y) > 1 {
                guard isBounce(from: old, to: new) else {
                    if !moved {
                        log("watch: \(id.url.lastPathComponent) moved \(old) -> \(new) mouse=\(NSEvent.mouseLocation) "
                            + "enter=\(String(describing: enterRect)) active=\(NSApp.isActive) monitor=\(mouseMonitor != nil)")
                    }
                    moved = true
                    continue
                }
                if bouncing[id] == nil {
                    log("bounce start: \(id.url.lastPathComponent)")
                    overlays[id]?.hide()
                }
                bouncing[id] = 0
            } else if let landed = bouncing[id] {
                // It rests about a second between hops (measured on macOS 27.3), so wait 1.5 s in place.
                if landed < 14 { bouncing[id] = landed + 1; continue }
                log("bounce end: \(id.url.lastPathComponent)")
                bouncing[id] = nil
                lost = true // a full read shows it again, in place
            }
        }
        if lost { refresh() } else if moved, motionTimer == nil { dockMoved() }
    }

    /// Dimmed icons that are bouncing, with how many readings in a row each has been back in place.
    var bouncing: [ItemID: Int] = [:]
    var listOrigin: CGPoint? // the Dock list's position at the last full read (AX coordinates)

    /// A bounce moves one icon across the Dock while the Dock itself stays put.
    func isBounce(from old: CGPoint, to new: CGPoint) -> Bool {
        guard abs(edge == .bottom ? new.x - old.x : new.y - old.y) <= 1, let was = listOrigin,
              let list = DockAX.list(), let now = DockAX.position(list) else { return false }
        return abs(now.x - was.x) <= 1 && abs(now.y - was.y) <= 1
    }

    func dockMoved() {
        if Settings.autohides {
            startFollowing() // shown by keyboard, say: follow it for as long as it's on screen
            if following { return }
        }
        dockWillAnimate(reason: "dock moving", evenWithoutOverlays: true)
    }

    // Restoring a minimized window, a Handoff icon going away and auto-hide slide the Dock without early notice.
    // So when any of these can happen, one position is checked 10 times a second.
    var motionTimer: Timer?
    var watched: (element: AXUIElement, position: CGPoint)?

    /// Watch the last dimmed icon: minimized windows sit at that end of the Dock, so it moves the most.
    /// With none on screen (auto-hidden), watch the Dock itself.
    func watchMotion(_ items: [DockIcon], list: CGRect?) {
        if let last = items.max(by: { $0.frame.minX + $0.frame.minY < $1.frame.minX + $1.frame.minY }) {
            watched = (last.element, last.frame.origin)
        } else if let list, let el = DockAX.list() {
            watched = (el, list.origin)
        } else {
            return stopWatchingMotion()
        }
        guard motionTimer == nil else { return }
        motionTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.checkMotion() }
        motionTimer?.tolerance = 0.02
    }

    func stopWatchingMotion() {
        motionTimer?.invalidate()
        motionTimer = nil
        watched = nil
    }

    func checkMotion() {
        guard !hovering, !following, settleTimer == nil, !checkingHides, let (element, old) = watched,
              let new = DockAX.position(element) else { return }
        if abs(new.x - old.x) > 1 || abs(new.y - old.y) > 1, !isBounce(from: old, to: new) { dockMoved() }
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
        let callback: AXObserverCallback = { _, _, name, refcon in
            guard let refcon else { return }
            let controller = Unmanaged<Controller>.fromOpaque(refcon).takeUnretainedValue()
            // An item added means the Dock is about to slide and resize its icons.
            if (name as String) == kAXCreatedNotification {
                controller.dockWillAnimate(reason: "dock item added")
            } else {
                controller.scheduleRefresh()
            }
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
        guard cursorNeeded else { return }
        mouseEventCount += 1
        if following { setFollowPace(idle: false) }
        // Enter on the smaller area (unmagnified Dock), leave on the larger one (magnified Dock),
        // so the trigger strip above an idle Dock stays small.
        let over = (hovering ? hoverRect : enterRect)?.contains(NSEvent.mouseLocation) ?? false
        guard over != hovering else { return }
        log("hover \(over) mouse=\(NSEvent.mouseLocation) rect=\(String(describing: hoverRect))")
        hovering = over
        settleTimer?.invalidate()
        settleTimer = nil
        if over {
            startFollowing()
        } else if !following {
            waitForDockToSettle()
        } // otherwise following ends by itself once the Dock has shrunk back
    }

    // MARK: Show Desktop

    /// While Show Desktop animates in or out (~0.45 s), macOS keeps showing our window as it was, though
    /// the Dock's icons keep moving. Only changes to the window itself, like its transparency, get through.
    lazy var showDesktop = ShowDesktopDetector()
    var hiddenForFreeze = false

    /// An icon moved while our window is frozen: hide the window until it can show the right place.
    func hideForFreeze() {
        guard !hiddenForFreeze else { return }
        log("frozen: hiding")
        hiddenForFreeze = true
        OverlayStrip.shared.setTransparent(true)
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            guard !self.showDesktop.isAnimating() else { return }
            t.invalidate()
            log("frozen: showing again")
            self.hiddenForFreeze = false
            let showing = self.overlays.values.filter(\.isShown)
            for o in showing { o.hideNow() }
            CATransaction.flush() // empty before it's visible, so the dimming fades in
            OverlayStrip.shared.setTransparent(false)
            for o in showing { o.show() }
        }
    }

    // MARK: Translucent icons

    var plate: Plate?
    var plateSignature = "" // what was behind the Dock when the plate's picture was taken
    var lastBackdrop = "" // what was behind it at the last check
    var shooting = false
    var lastShot = Date.distantPast
    var confirmShot = false // take one more once the background has had time to settle
    var shotFailed = false // use the tint until a picture works

    var translucent: Bool { Settings.translucent && DockCamera.allowed }

    /// Overlays wait for the first picture instead of flashing the tint. Not with auto-hide: the picture can't be
    /// taken until the Dock is out, and the icons are visible before that.
    var waitingForPlate: Bool { translucent && !Settings.autohides && plate == nil && !shotFailed }

    /// Everything the Dock's background is made from, without taking a picture: the windows that reach behind it
    /// (the wallpaper is one), the Dock's own frame, and light or dark mode.
    func backdropSignature(list: CGRect) -> String {
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let behind = windows.compactMap { w -> String? in
            guard (w[kCGWindowLayer as String] as? Int ?? 0) < dockLevel,
                  let bounds = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.intersects(list) else { return nil }
            return "\(w[kCGWindowNumber as String] ?? 0):\(bounds)"
        }
        let wallpaper = NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.path }
        return "\(list) \(NSApp.effectiveAppearance.name.rawValue) \(wallpaper) \(behind)"
    }

    /// Takes a new picture if the background changed. While it keeps changing (a window being dragged, Spaces
    /// sliding), once a second; otherwise as soon as it's the same twice in a row.
    func updatePlate() {
        guard translucent, !Settings.autohides, !shooting, !overlays.isEmpty || waitingForPlate, !hovering, !following, settleTimer == nil,
              let el = DockAX.list(), let list = DockAX.frame(el), visibleFraction(list) >= 0.9 else { return }
        let now = backdropSignature(list: list), steady = now == lastBackdrop
        lastBackdrop = now
        let age = Date().timeIntervalSince(lastShot)
        guard plate == nil && !shotFailed || (now != plateSignature && (steady || age > 1))
            || (confirmShot && age > 2) || age > 300 else { return }
        // The Dock's glass eases to its new colour for a while after what's behind it changes.
        confirmShot = now != plateSignature
        takePlate(signature: now)
    }

    var lastRevealCheck = 0.0

    /// The same for an auto-hiding Dock, which is only on screen while it's followed. Called while it isn't moving.
    /// Until this has taken a new picture, the last one is used: it slides in with the Dock.
    func updateRevealedPlate(at now: Double) {
        guard translucent, !shooting, !overlays.isEmpty, now - lastRevealCheck > 0.1 else { return }
        lastRevealCheck = now
        guard let el = DockAX.list(), let list = DockAX.frame(el), visibleFraction(list) > 0.99,
              abs(outer(list) - outer(shownList(list))) < 1,
              let screen = screensAX.first(where: { $0.intersects(list) }) else { return }
        // The whole edge of the screen, since the Dock's own frame changes as it magnifies.
        let area = edge == .bottom ? CGRect(x: screen.minX, y: list.minY, width: screen.width, height: screen.maxY - list.minY)
            : CGRect(x: edge == .left ? screen.minX : list.minX, y: screen.minY,
                     width: edge == .left ? list.maxX - screen.minX : screen.maxX - list.minX, height: screen.height)
        let signature = backdropSignature(list: area), age = Date().timeIntervalSince(lastShot)
        guard plate == nil && !shotFailed || signature != plateSignature || (confirmShot && age > 1) || age > 300 else { return }
        confirmShot = signature != plateSignature
        takePlate(signature: signature)
    }

    func takePlate(signature: String) {
        guard let primary = NSScreen.screens.first else { return }
        let before = DockAX.appItems()
        guard let list = before.list, following || dockAtRest(before.items, others: before.others) else { return }
        shooting = true
        lastShot = Date()
        let strip = stripFrame(list: list, primaryHeight: primary.frame.height)
        let edge = edge
        DockCamera.shoot(strip) { [weak self] shot in
            guard let self else { return }
            self.shooting = false
            let after = DockAX.appItems()
            guard after.items.map(\.frame) == before.items.map(\.frame), after.list == before.list else {
                log("plate: the Dock moved during the shot")
                self.lastShot = .distantPast // the next check tries again
                return self.waitingForPlate ? DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.refresh() } : ()
            }
            let vertical = edge != .bottom
            let made = shot.flatMap { shot -> CGImage? in
                let scale = CGFloat(shot.width) / strip.width
                let top = primary.frame.height - strip.maxY // the picture's top in AX coordinates
                func pixels(_ from: CGFloat, _ to: CGFloat) -> Range<Int> {
                    let low = Int((from * scale).rounded())
                    return low..<max(low, Int((to * scale).rounded()))
                }
                // Items sit side by side, so their ends are the middles of the gaps.
                let spans = (before.items.map(\.frame) + before.others)
                    .sorted { vertical ? $0.minY < $1.minY : $0.minX < $1.minX }
                    .map { f -> (along: Range<Int>, across: Range<Int>) in
                        let icon = self.liveIconRect(for: f, list: list, primaryHeight: primary.frame.height)
                        let low = vertical ? icon.minX - strip.minX : strip.maxY - icon.maxY
                        let high = vertical ? icon.maxX - strip.minX : strip.maxY - icon.minY
                        let margin = icon.width * 0.1 // what an overlay covers past the icon
                        // Not past the icon on the side nearest the screen edge, where the running-app dots are.
                        return (vertical ? pixels(f.minY - top, f.maxY - top) : pixels(f.minX - strip.minX, f.maxX - strip.minX),
                                edge == .left ? pixels(low, high + margin) : pixels(low - margin, high))
                    }
                return Plate.paintingOutIcons(in: shot, spans: spans, vertical: vertical)
            }
            log("plate: \(made == nil ? "failed" : "taken")")
            self.shotFailed = made == nil
            self.plateSignature = signature
            if let made {
                let plate = Plate(image: made, frame: strip)
                self.plate = plate
                if self.following { for o in self.overlays.values { o.adopt(plate, scale: self.followScale) } }
            }
            self.refresh()
        }
    }

    /// Settings or permission changed.
    func resetPlate() {
        plate = nil
        shotFailed = false
        refresh()
    }

    // MARK: Auto-hide

    /// How far out (toward the screen edge) a rectangle reaches. AX coordinates.
    func outer(_ r: CGRect) -> CGFloat {
        switch edge {
        case .bottom: return r.maxY
        case .right: return r.maxX
        case .left: return -r.minX
        }
    }

    func movedOut(_ r: CGRect, by d: CGFloat) -> CGRect {
        switch edge {
        case .bottom: return r.offsetBy(dx: 0, dy: d)
        case .right: return r.offsetBy(dx: d, dy: 0)
        case .left: return r.offsetBy(dx: -d, dy: 0)
        }
    }

    /// The screens in AX coordinates.
    var screensAX: [CGRect] {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSScreen.screens.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
    }

    /// How much of the Dock's thickness is on screen: 0 when auto-hidden, 1 when shown.
    func visibleFraction(_ list: CGRect) -> CGFloat {
        screensAX.map { s in
            let r = s.intersection(list)
            return r.isNull ? 0 : edge == .bottom ? r.height / list.height : r.width / list.width
        }.max() ?? 0
    }

    /// Where an auto-hiding Dock is once it's fully shown: this far from the screen edge (measured on macOS 27).
    static let shownGap: CGFloat = 10
    func shownList(_ list: CGRect) -> CGRect {
        guard Settings.autohides,
              let screen = screensAX.min(by: { abs(outer($0) - outer(list)) < abs(outer($1) - outer(list)) }) else { return list }
        return movedOut(list, by: min(0, outer(screen) - Self.shownGap - outer(list)))
    }

    /// Tells the overlays how far the Dock has slid out from where it's shown.
    func setSlide(_ list: CGRect) {
        let d = outer(list) - outer(shownList(list))
        switch edge {
        case .bottom: OverlayView.slide = CGVector(dx: 0, dy: -d)
        case .right: OverlayView.slide = CGVector(dx: d, dy: 0)
        case .left: OverlayView.slide = CGVector(dx: -d, dy: 0)
        }
    }

    /// How much further out icons' item frames reach than the Dock's own frame. nil until read while it's hidden.
    var itemOverhang: CGFloat?

    /// While an auto-hiding Dock slides, its own frame is rounded and can be a step behind its icons.
    /// So work out where it is from an icon that isn't magnified.
    func exactList(_ list: CGRect, frames: [CGRect]) -> CGRect {
        guard Settings.autohides, let itemOverhang else { return list }
        func length(_ f: CGRect) -> CGFloat { edge == .bottom ? f.width : f.height }
        guard let icon = frames.filter({ abs(length($0) - restLength) < 1.5 }).min(by: { length($0) < length($1) }) else { return list }
        var position = outer(icon) - itemOverhang
        if abs(position - position.rounded()) < 0.1 { position = position.rounded() }
        return movedOut(list, by: position - outer(list))
    }

    // MARK: Following magnification

    var follower: DispatchSourceTimer?
    var followActivity: NSObjectProtocol?
    var following: Bool { follower != nil }
    var followScale: CGFloat = 2 // pixels per point on the Dock's screen
    var restLength: CGFloat = 0 // an app item's length along the Dock, unmagnified
    /// How much thicker the Dock is than `restLength`, whatever size it is. nil until it's been read at rest.
    var restPadding: CGFloat?

    /// The Dock can resize during a hover, e.g. to make room for a minimized window. Magnification doesn't
    /// change its thickness, so that gives the new resting length roughly (it's rounded), and an icon away
    /// from the cursor gives it exactly.
    func updateRestLength(_ frames: [CGRect], list: CGRect) {
        guard let restPadding else { return }
        let rough = (edge == .bottom ? list.height : list.width) - restPadding
        let exact = frames.map { edge == .bottom ? $0.width : $0.height }.filter { abs($0 - rough) < 1.5 }.min()
        guard let exact, abs(exact - restLength) > 0.05 else { return }
        log("follow: resting length \(restLength) -> \(exact)")
        restLength = exact
    }
    /// Of the dimmed icons and the Dock's two end items, the one nearest the cursor: no dimmed icon moves unless
    /// it does. (Magnification moves the icons near the cursor; anything else moves them all.)
    var probe: (element: AXUIElement, frame: CGRect)?
    var lastCursor = NSPoint.zero
    var lastChange = 0.0 // when an icon or the cursor last moved
    var lastDockMove = 0.0
    var lastRestCheck = 0.0
    /// Dimming can be hidden, waiting for the Dock to settle, when the cursor arrives. Following knows where the
    /// icons are, so its first placement shows it again.
    var reshow = false
    var followIdle = false
    var followStats: [Double] = [] // read times in ms, for the debug log
    // Also for the debug log: passes the last read took, reads repeated, checks that came late, when the last one ran.
    var lastPasses = 0, followRepeats = 0, followLate = 0, lastFollowTick = 0.0

    /// Keep the dimming on its icons while the Dock magnifies. The Dock moves icons several times per
    /// screen refresh, and the screen shows the last move. So check every 2 ms and follow every move:
    /// once per refresh left the dimming behind by a varying amount, which looked jittery.
    func startFollowing() {
        guard !following, restLength > 0 else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.screens[0]
        followScale = screen.backingScaleFactor
        for o in overlays.values { o.beginLive(side: max(Settings.largeSize, Settings.tileSize), scale: followScale) }
        probe = nil
        reshow = true
        lastChange = CACurrentMediaTime()
        lastDockMove = lastChange
        followStats = []
        followRepeats = 0
        followLate = 0
        lastFollowTick = 0
        // Without this macOS may delay a background app's timers.
        followActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                               reason: "Following Dock magnification")
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in self?.followDock() }
        follower = timer
        followIdle = true
        setFollowPace(idle: false)
        timer.resume()
        log("follow start")
        // An auto-hidden Dock has no overlays yet. Add them now, so they slide in with it. Nor does one the cursor
        // reached before the first picture was taken: use the tint until the cursor leaves.
        if Settings.autohides || waitingForPlate, enabled, trusted, let primary = NSScreen.screens.first {
            dimWhileFollowing(hiddenURLs, primaryHeight: primary.frame.height)
        }
    }

    /// The cursor can rest at the Dock's edge for hours, so check less often when nothing moves. Still often
    /// enough for `ShowDesktopDetector`, which needs readings less than 50 ms apart.
    func setFollowPace(idle: Bool) {
        guard let follower, idle != followIdle else { return }
        followIdle = idle
        lastFollowTick = 0
        if idle {
            follower.schedule(deadline: .now() + 0.03, repeating: .milliseconds(30), leeway: .milliseconds(5))
        } else {
            follower.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .nanoseconds(0))
        }
    }

    func stopFollowing() {
        guard let timer = follower else { return }
        timer.cancel()
        follower = nil
        if let activity = followActivity { ProcessInfo.processInfo.endActivity(activity) }
        followActivity = nil
        for o in overlays.values { o.endLive() }
        let sorted = followStats.sorted()
        if let worst = sorted.last {
            log(String(format: "follow stop reads=\(sorted.count) median=%.2f ms worst=%.1f ms repeats=\(followRepeats) late=\(followLate)",
                       sorted[sorted.count / 2], worst))
        } else {
            log("follow stop reads=0")
        }
    }

    /// The Dock can be moved to another edge while it's being followed, and refreshes, which look for that,
    /// wait until following ends. So start over.
    func restartIfEdgeChanged(_ list: CGRect) -> Bool {
        guard let primary = NSScreen.screens.first, Self.edge(of: list, primary: primary.frame) != edge else { return false }
        log("follow: the Dock changed edge")
        stopFollowing()
        hovering = false
        for o in overlays.values { o.hideNow() }
        removeAll()
        refresh()
        return true
    }

    func followDock() {
        let started = CACurrentMediaTime()
        let cursor = NSEvent.mouseLocation
        if cursor != lastCursor { lastCursor = cursor; lastChange = started }
        defer { setFollowPace(idle: started - lastChange > 0.3) }
        if logging {
            // Checks are due every 2 ms. One that comes late leaves the dimming behind its icon.
            if !followIdle, lastFollowTick > 0, started - lastFollowTick > 0.02 {
                followLate += 1
                log(String(format: "follow: late check, %.1f ms after the last", (started - lastFollowTick) * 1000))
            }
            lastFollowTick = started
        }
        let frozen = showDesktop.isAnimating()
        if let probe, DockAX.frame(probe.element) == probe.frame {
            if Settings.autohides, started - lastDockMove > 0.05 { updateRevealedPlate(at: started) }
            guard started - max(lastDockMove, lastRestCheck) > 0.05 else { return }
            if !hovering {
                lastRestCheck = started
                let (list, items, others, _) = DockAX.appItems()
                if let list, restartIfEdgeChanged(list) { return }
                if !dockAtRest(items, others: others) {
                    lastChange = started // about to move, e.g. when a menu closes: keep checking often
                } else if !Settings.autohides || list.map(visibleFraction) ?? 0 == 0 { // else it'll slide away soon
                    stopFollowing()
                    refresh()
                }
            } else if Settings.autohides, started - lastDockMove > 1, enterRect?.contains(cursor) != true {
                // The cursor touched the edge, but the Dock never came, or it left without the cursor.
                lastRestCheck = started
                if let el = DockAX.list(), let list = DockAX.frame(el), visibleFraction(list) == 0 {
                    hovering = false
                    stopFollowing()
                    refresh()
                }
            }
            return
        }
        lastChange = started
        lastDockMove = started
        guard let primary = NSScreen.screens.first, let listElement = DockAX.list(),
              let children = DockAX.attr(listElement, kAXChildrenAttribute) as? [AXUIElement],
              let firstItem = children.first, let lastItem = children.last else {
            stopFollowing()
            hovering = false
            return refresh()
        }
        // Only the dimmed icons still in the Dock are read, plus its two end items: at least one of those
        // isn't magnified, which gives the resting length and the Dock's exact position.
        var present: [(id: ItemID, overlay: Overlay, element: AXUIElement)] = []
        for (id, overlay) in overlays {
            if let el = elements[id], children.contains(where: { CFEqual($0, el) }) {
                present.append((id, overlay, el))
            } else {
                overlay.hideNow() // its icon left the Dock, e.g. it's being dragged out
                noteDragged(id.url)
            }
        }
        // Cocoa and AX share the x axis; y is flipped.
        let along = edge == .bottom ? cursor.x : primary.frame.height - cursor.y
        let frames = liveFrames(present.map(\.element) + [firstItem, lastItem], along: along)
        if logging {
            let ms = (CACurrentMediaTime() - started) * 1000
            followStats.append(ms)
            if ms > 4 { log(String(format: "follow: slow read %.1f ms passes=\(lastPasses) icons=\(present.count)", ms)) }
        }
        let known = frames.compactMap { $0 }
        guard let rawList = DockAX.frame(listElement), !known.isEmpty else {
            stopFollowing()
            hovering = false
            return refresh()
        }
        if restartIfEdgeChanged(rawList) { return }

        updateRestLength(known, list: rawList)
        let list = exactList(rawList, frames: known)
        setSlide(list)
        var moved = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (item, frame) in zip(present, frames) {
            guard let frame else { item.overlay.hideNow(); continue }
            if item.overlay.placeLive(liveIconRect(for: frame, list: list, primaryHeight: primary.frame.height)) { moved = true }
        }
        CATransaction.commit()
        if reshow {
            reshow = false
            for (item, frame) in zip(present, frames) where frame != nil && bouncing[item.id] == nil { item.overlay.show() }
        }
        if moved, frozen { hideForFreeze() }
    }

    /// The frames of these Dock items, while following. (Reading every item in the Dock took twice as long.)
    /// The Dock can move partway through a read, which leaves some icons with old positions. So the probe is
    /// read first and again at the end: if it moved in between, read again.
    func liveFrames(_ wanted: [AXUIElement], along: CGFloat) -> [CGRect?] {
        func distance(_ f: CGRect) -> CGFloat { abs((edge == .bottom ? f.midX : f.midY) - along) }
        var frames: [CGRect?] = []
        for pass in 1...3 {
            lastPasses = pass
            if pass > 1 { followRepeats += 1 }
            let first = probe?.element
            let firstFrame = first.flatMap(DockAX.frame)
            frames = wanted.map { el in first.map { CFEqual($0, el) } == true ? firstFrame : DockAX.frame(el) }
            let nearest = zip(wanted, frames).compactMap { el, f in f.map { (element: el, frame: $0) } }
                .min { distance($0.frame) < distance($1.frame) }
            probe = nearest
            // The last probe was nearest the cursor a moment ago, so it still tells. Only with none is the read
            // done again, with the new one first: reading again each time the probe changed doubled a read in five.
            guard nearest != nil, let first, let firstFrame else {
                if nearest == nil { return frames }
                continue
            }
            if DockAX.frame(first) == firstFrame { return frames }
        }
        log("follow: still inconsistent after 3 reads")
        return frames
    }

    /// Where a magnified icon is. It grows away from the screen edge, and the spacing around it doesn't grow.
    func liveIconRect(for f: CGRect, list: CGRect, primaryHeight: CGFloat) -> NSRect {
        let gap = Self.spacing
        let restSide = restLength - gap
        let side = (edge == .bottom ? f.width : f.height) - gap
        // The Dock's position is whole points except while it slides (auto-hide). Round as if it were whole,
        // so that the dimming slides smoothly and ends in the right place.
        let start = edge == .bottom ? list.minY : list.minX
        let part = start - start.rounded()
        var x: CGFloat, yTop: CGFloat
        switch edge {
        case .bottom: x = f.midX - side / 2; yTop = (list.midY - part + Self.acrossOffset - restSide / 2).rounded() + part + restSide - side
        case .right: x = (list.midX - part + Self.acrossOffset - restSide / 2).rounded() + part + restSide - side; yTop = f.midY - side / 2
        case .left: x = (list.midX - part - Self.acrossOffset - restSide / 2).rounded() + part; yTop = f.midY - side / 2
        }
        return NSRect(x: x, y: primaryHeight - yTop - side, width: side, height: side)
    }

    /// An app can be launched already hidden.
    @objc func appDidLaunch(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.isHidden {
            hiddenApps.insert(app)
        }
        refresh()
    }

    /// An app with a Dock icon launching or quitting makes the Dock slide and resize its icons for
    /// about half a second (measured: ~0.35 s on launch, ~0.6 s on quit). Fade out, wait for the
    /// icons to stop, then fade back in at the final positions.
    @objc func appLaunchedOrQuit(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let app, note.name == NSWorkspace.didTerminateApplicationNotification { hiddenApps.remove(app) }
        // Background apps don't appear in the Dock; nothing moves. (At "will launch" the policy
        // may not be known yet, so only rule out apps that are known not to be regular.)
        if let app, app.activationPolicy != .regular, note.name != NSWorkspace.willLaunchApplicationNotification {
            return refresh()
        }
        // While the Dock is followed its moves are tracked anyway, but a hidden app that quit must still be undimmed.
        if hovering || following { return refresh() }
        dockWillAnimate(reason: "\(app?.localizedName ?? "?") \(note.name.rawValue)")
    }

    /// Hiding an app takes its minimized windows out of the Dock, which then slides and resizes like
    /// a quit. Wait for that before showing the new overlay.
    @objc func appHid(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            rescanHidden()
            return refresh()
        }
        hiddenApps.insert(app)
        // Nothing minimized: nothing will move, so dim at once.
        guard checkingHides || (!Settings.minimizesIntoApp && DockAX.hasMinimizedItems()) else { return refresh() }
        hidesToCheck.append(app.processIdentifier)
        hideCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.checkHides() }
        hideCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    /// Apps hidden together (⌘⌥H) are checked as a group, so that one without minimized windows
    /// doesn't appear dimmed just before another makes the Dock move. Overlays wait for the answer.
    var hidesToCheck: [pid_t] = []
    var hideCheck: DispatchWorkItem?
    var hideChecksRunning = 0
    var checkingHides: Bool { !hidesToCheck.isEmpty || hideChecksRunning > 0 }

    func checkHides() {
        let pids = hidesToCheck
        hidesToCheck = []
        hideChecksRunning += 1
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let willMove = pids.contains { Self.hasMinimizedWindows($0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.hideChecksRunning -= 1
                if willMove, !self.following { // while following, its moves are tracked anyway
                    self.dockWillAnimate(reason: "hidden with minimized windows", evenWithoutOverlays: true)
                } else {
                    self.refresh()
                }
            }
        }
    }

    /// Unhiding (e.g. with ⌘-Tab) puts the minimized windows back in the Dock, which resizes again.
    @objc func appUnhid(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            rescanHidden()
            return refresh()
        }
        hiddenApps.remove(app)
        refresh() // undim it right away
        guard !overlays.isEmpty, !Settings.minimizesIntoApp else { return }
        // An app that's busy unhiding can take a while to answer, so don't wait for it here.
        let pid = app.processIdentifier, name = app.localizedName ?? "?"
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard Self.hasMinimizedWindows(pid) else { return }
            DispatchQueue.main.async { self?.dockWillAnimate(reason: "\(name) unhidden with minimized windows") }
        }
    }

    static func hasMinimizedWindows(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25) // don't stall on an unresponsive app
        for window in DockAX.attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            AXUIElementSetMessagingTimeout(window, 0.25) // the app's timeout doesn't cover its windows
            var value: AnyObject?
            let result = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value)
            if result == .cannotComplete { return false } // stopped answering: don't try every window
            if value as? Bool == true { return true }
        }
        return false
    }

    /// `evenWithoutOverlays`: also hold back an overlay that's about to appear.
    func dockWillAnimate(reason: String, evenWithoutOverlays: Bool = false) {
        guard evenWithoutOverlays || !overlays.isEmpty, !hovering, !following else { return }
        log("dock animating: \(reason)")
        settleTimer?.invalidate()
        settleTimer = nil
        for o in overlays.values { o.hide() }
        // The animation can start a moment after the notification, so wait at least 0.25 s and
        // require ~0.1 s without movement. Overlays follow their icons while they fade out.
        waitForDockToSettle(minimumWait: 0.25, stableFrames: 6, timeout: 1.5, followDuringFade: true)
    }

    /// After the cursor leaves, the Dock animates back from magnification. Show overlays once
    /// item frames are unchanged for a few frames in a row (or after a fallback timeout).
    func waitForDockToSettle(minimumWait: TimeInterval = 0, stableFrames: Int = 2, timeout: TimeInterval = 1,
                             followDuringFade: Bool = false) {
        var last: [CGRect] = []
        var stableCount = 0
        var tick = 0
        let started = Date()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            // Past the timeout the Dock is still magnified (e.g. frozen mid-drag): check less often.
            tick += 1
            if Date().timeIntervalSince(started) > timeout, tick % 6 != 0 { return }
            let (list, items, others, _) = DockAX.appItems()
            if followDuringFade, Date().timeIntervalSince(started) < Overlay.fadeOut + 0.05,
               let list, let primary = NSScreen.screens.first {
                for item in items {
                    self.overlays[item.id]?.place(self.iconRect(for: item.frame, list: list, primaryHeight: primary.frame.height))
                }
            }
            let frames = items.map(\.frame)
            stableCount = frames == last ? stableCount + 1 : 0
            last = frames
            let elapsed = Date().timeIntervalSince(started)
            // Never show over a magnified Dock: dragging an icon out freezes it magnified, and the
            // icons stop moving while still enlarged and raised.
            guard self.dockAtRest(items, others: others) else { return }
            if (stableCount >= stableFrames && elapsed >= minimumWait) || elapsed > timeout {
                t.invalidate()
                self.settleTimer = nil
                self.refresh()
            }
        }
    }

    /// The full screen edge the Dock is on, deep enough for magnified icons.
    func stripFrame(list: CGRect, primaryHeight: CGFloat) -> NSRect {
        let dock = NSRect(x: list.minX, y: primaryHeight - list.maxY, width: list.width, height: list.height)
        let centre = NSPoint(x: dock.midX, y: dock.midY)
        let screen = (NSScreen.screens.first { $0.frame.contains(centre) } ?? NSScreen.screens[0]).frame
        let depth = (max(Settings.tileSize, Settings.largeSize) + 60).rounded(.up)
        switch edge {
        case .left: return NSRect(x: screen.minX, y: screen.minY, width: depth, height: screen.height)
        case .right: return NSRect(x: screen.maxX - depth, y: screen.minY, width: depth, height: screen.height)
        case .bottom: return NSRect(x: screen.minX, y: screen.minY, width: screen.width, height: depth)
        }
    }

    /// Unmagnified, every app item has the same length along the Dock, and nothing is longer. Folders and the
    /// Trash count too: magnifying only those still pushes the apps aside, e.g. while a folder's menu is open.
    func dockAtRest(_ items: [DockIcon], others: [CGRect]) -> Bool {
        func length(_ f: CGRect) -> CGFloat { edge == .bottom ? f.width : f.height }
        let lengths = items.map { length($0.frame) }
        guard let lo = lengths.min(), let hi = (lengths + others.map(length)).max() else { return true }
        if hi - lo > 1 { log("not at rest: \(lo) to \(hi)") }
        return hi - lo <= 1
    }

    /// Extra margin outside the Dock where fading starts, so the fade is mostly done before
    /// magnification starts moving icons (a fast cursor can otherwise catch overlays out of place).
    static let approachMargin: CGFloat = 20

    /// Where the cursor brings out an auto-hidden Dock: the very edge of its screen.
    func edgeRect(list: CGRect, primaryHeight: CGFloat) -> NSRect {
        let r = makeHoverRect(list: list, primaryHeight: primaryHeight, magnified: true), depth: CGFloat = 5
        switch edge {
        case .left: return NSRect(x: r.minX, y: r.minY, width: depth, height: r.height)
        case .right: return NSRect(x: r.maxX - depth, y: r.minY, width: depth, height: r.height)
        case .bottom: return NSRect(x: r.minX, y: r.minY, width: r.width, height: depth)
        }
    }

    /// The Dock's unmagnified frame, grown toward the screen centre by the approach margin, plus the
    /// extra size of magnified icons when `magnified` is true.
    func makeHoverRect(list: CGRect, primaryHeight: CGFloat, magnified: Bool) -> NSRect {
        var r = NSRect(x: list.minX, y: primaryHeight - list.maxY, width: list.width, height: list.height)
        let grow = (magnified ? max(Settings.largeSize - Settings.tileSize, 0) : 0) + Self.approachMargin
        switch edge {
        case .left: r.size.width += grow
        case .right: r.origin.x -= grow; r.size.width += grow
        case .bottom: r.size.height += grow
        }
        // The same margin past both ends, in case the cursor coming in along the screen edge magnifies the end
        // icons before it reaches the list. (The magnified area below already runs the whole edge.)
        if !magnified {
            r = edge == .bottom ? r.insetBy(dx: -Self.approachMargin, dy: 0) : r.insetBy(dx: 0, dy: -Self.approachMargin)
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
            // A magnified Dock is also longer than the unmagnified one (~58 pt past each end, measured),
            // so the leave area runs the full length of the screen edge.
            if magnified {
                switch edge {
                case .left, .right: r.origin.y = screen.minY; r.size.height = screen.height
                case .bottom: r.origin.x = screen.minX; r.size.width = screen.width
                }
            }
        }
        return r
    }

    // MARK: Settings window

    lazy var settingsModel = SettingsModel(controller: self)

    // MARK: Updates (Sparkle)

    /// Checks the appcast daily (SUEnableAutomaticChecks in Info.plist) and on request.
    lazy var updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self,
                                                              userDriverDelegate: self)

    @objc func checkForUpdates(_ sender: Any?) { updaterController.checkForUpdates(sender) }

    func showSettings() {
        // A Dock icon and menus (for ⌘W and ⌘Q) only while the window is open.
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            NSApp.mainMenu = makeMainMenu()
        }
        if settingsWindow == nil { settingsWindow = makeSettingsWindow() }
        settingsModel.reload()
        checkPermission()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
        settingsWindow?.orderFrontRegardless() // in front even if macOS declines to activate the app
    }

    func makeSettingsWindow() -> NSWindow {
        let host = NSHostingController(rootView: SettingsView(model: settingsModel))
        host.sizingOptions = [.preferredContentSize]
        host.safeAreaRegions = [] // the content runs under the clear title bar
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.title = "dimsum"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        // Done, ⌘W and ⌘Q close the window; a close button would need a row of its own.
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        // ⌘Q closes the window and leaves dimsum running. Holding Option turns it into the real quit.
        appMenu.addItem(withTitle: "Quit dimsum", action: #selector(closeSettings), keyEquivalent: "q").target = self
        let quitCompletely = makeQuitCompletelyItem()
        quitCompletely.keyEquivalent = "q"
        quitCompletely.keyEquivalentModifierMask = [.command, .option]
        quitCompletely.isAlternate = true
        appMenu.addItem(quitCompletely)
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        return main
    }

    @objc func closeSettings() { settingsWindow?.performClose(nil) }

    /// The real quit, in the app menu (with Option) and the Dock menu.
    func makeQuitCompletelyItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Quit Completely", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        item.target = NSApp
        return item
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(makeQuitCompletelyItem())
        return menu
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("login item: \(error)")
        }
    }

    /// Dock background, roughly. The overlay blends the icon toward it, like the old translucent look.
    /// The Dock's colour follows the wallpaper, which can change with light/dark mode, so it's a
    /// manual setting, kept separately for each mode.
    func tint() -> NSColor {
        NSColor(white: Settings.tintWhite, alpha: Settings.opacity)
    }

    @objc func refresh() {
        let nowHidden = hiddenURLs
        // Worked out here, not from the hide notification: a rescan can see the app as hidden
        // before its notification arrives.
        justHidden.formUnion(nowHidden.subtracting(lastHidden))
        lastHidden = nowHidden
        let hidden: Set<URL> = enabled && trusted ? nowHidden : []
        // Forget remembered badges only once their app is unhidden. Not when its item is briefly missing
        // from the Dock's list (it is, mid-drag) or the Dock is off screen (auto-hide).
        for url in knownBadges.keys where !hidden.contains(url) { log("badge forgotten: \(url.lastPathComponent)") }
        knownBadges = knownBadges.filter { hidden.contains($0.key) }
        draggedOut.formIntersection(hidden)
        justHidden.formIntersection(hidden)
        guard !hidden.isEmpty, let primary = NSScreen.screens.first else {
            setCursorNeeded(false)
            stopWatchingMotion()
            return removeAll()
        }
        // Clicking a dimmed icon undims it at once, even while the Dock is magnified.
        if following {
            for (id, overlay) in overlays where !hidden.contains(id.url) {
                overlays[id] = nil
                overlay.hideNow()
            }
            if !checkingHides { dimWhileFollowing(hidden, primaryHeight: primary.frame.height) }
        }
        // While following or settling, positions are in flux.
        guard !hovering, !following, settleTimer == nil, !checkingHides else { return }

        pendingRefresh?.cancel()
        lastSignature = DockAX.signature()
        lastFullRead = Date()
        let (list, items, others, canSlide) = DockAX.appItems()
        let dimmed = itemsToDim(items, hidden: hidden)
        if !items.isEmpty {
            for url in knownBadges.keys where !items.contains(where: { $0.url == url }) { noteDragged(url) }
        }
        elements = Dictionary(uniqueKeysWithValues: dimmed.map { ($0.id, $0.element) })
        bouncing = bouncing.filter { elements[$0.key] != nil }
        // A bouncing icon was read off its resting place: keep the place it had.
        positions = Dictionary(uniqueKeysWithValues: dimmed.map { item in
            (item.id, bouncing[item.id] != nil ? positions[item.id] ?? item.frame.origin : item.frame.origin)
        })
        listOrigin = list?.origin
        if canSlide || Settings.autohides { watchMotion(dimmed, list: list) } else { stopWatchingMotion() }
        if let list {
            let new = Self.edge(of: list, primary: primary.frame)
            if new != edge { itemOverhang = nil }
            edge = new
        }
        // Following is only needed when magnification or auto-hide moves icons around.
        let shown = Settings.magnifies || Settings.autohides ? list.map(shownList) : nil
        hoverRect = shown.map { makeHoverRect(list: $0, primaryHeight: primary.frame.height, magnified: true) }
        enterRect = shown.map {
            Settings.autohides ? edgeRect(list: $0, primaryHeight: primary.frame.height)
                : makeHoverRect(list: $0, primaryHeight: primary.frame.height, magnified: false)
        }
        let atRest = dockAtRest(items, others: others)
        if atRest, let list, let first = items.first {
            restLength = edge == .bottom ? first.frame.width : first.frame.height
            restPadding = (edge == .bottom ? list.height : list.width) - restLength
            learnSpacing(list: list)
            if Settings.autohides, visibleFraction(list) == 0 {
                let overhang = outer(first.frame) - outer(list)
                if overhang != itemOverhang { log("auto-hidden at \(edge): list=\(list) first=\(first.frame) overhang=\(overhang)") }
                itemOverhang = overhang
            }
        }
        // Nothing was dimmed until now, so the Dock may never have been read at rest. Icons away from the
        // cursor aren't magnified.
        if restLength == 0 { restLength = items.map { edge == .bottom ? $0.frame.width : $0.frame.height }.min() ?? 0 }
        setCursorNeeded(enterRect != nil)
        guard !hovering else { // the cursor was already over the Dock
            if following { dimWhileFollowing(hidden, primaryHeight: primary.frame.height) }
            return
        }
        // An auto-hiding Dock is about to slide away again: follow it for as long as it's on screen.
        if Settings.autohides, let list, visibleFraction(list) > 0 {
            startFollowing()
            if following { return }
        }
        // Dock auto-hidden or off-screen: hide overlays.
        guard let list, visibleFraction(list) >= 0.9 else {
            for o in overlays.values { o.hideNow() } // nothing left under them to fade over
            return removeAll()
        }
        // Dock still magnified (e.g. an icon is being dragged out): wait until it shrinks back.
        if !atRest {
            for o in overlays.values { o.hide() }
            return waitForDockToSettle()
        }

        OverlayStrip.shared.setFrame(stripFrame(list: list, primaryHeight: primary.frame.height))
        OverlayView.slide = .zero
        if !dimmed.isEmpty, waitingForPlate { return updatePlate() } // comes back here when it's taken
        let tint = tint(), plate = translucent ? plate : nil
        let scale = NSScreen.screens.first { $0.frame.intersects(OverlayStrip.shared.frame) }?.backingScaleFactor ?? 2
        for item in dimmed {
            let overlay = overlays[item.id] ?? Overlay(url: item.url)
            overlays[item.id] = overlay
            if bouncing[item.id] != nil { continue } // shown again once it lands
            overlay.update(frame: iconRect(for: item.frame, list: list, primaryHeight: primary.frame.height), tint: tint,
                           badge: resolvedBadge(url: item.url, reported: item.badge), plate: plate, scale: scale,
                           instant: justHidden.contains(item.url))
        }
        justHidden.subtract(dimmed.map(\.url))
        for (id, overlay) in overlays where elements[id] == nil {
            overlays[id] = nil
            overlay.hide()
        }
    }

    /// With several copies of an app running, the Dock doesn't say which item is whose, so dim
    /// them only when every copy is hidden.
    func itemsToDim(_ items: [DockIcon], hidden: Set<URL>) -> [DockIcon] {
        let itemCounts = Dictionary(items.map { ($0.url, 1) }, uniquingKeysWith: +)
        let hiddenCounts = Dictionary(hiddenApps.compactMap { $0.bundleURL.map { ($0.standardizedFileURL, 1) } }, uniquingKeysWith: +)
        return items.filter {
            hidden.contains($0.url) && (itemCounts[$0.url] == 1 || hiddenCounts[$0.url, default: 0] >= itemCounts[$0.url]!)
        }
    }

    /// Apps hidden while the cursor is on the Dock are dimmed at once, at their magnified size.
    func dimWhileFollowing(_ hidden: Set<URL>, primaryHeight: CGFloat) {
        guard hidden.contains(where: { url in !overlays.keys.contains { $0.url == url } }) else { return }
        let (rawList, items, _, _) = DockAX.appItems()
        guard let rawList else { return }
        updateRestLength(items.map(\.frame), list: rawList)
        let list = exactList(rawList, frames: items.map(\.frame))
        let offScreen = Settings.autohides && visibleFraction(list) < 0.1 // no need to fade in
        OverlayStrip.shared.setFrame(stripFrame(list: shownList(list), primaryHeight: primaryHeight))
        setSlide(list)
        for item in itemsToDim(items, hidden: hidden) where overlays[item.id] == nil {
            log("follow: adding \(item.url.lastPathComponent)")
            let overlay = Overlay(url: item.url)
            overlays[item.id] = overlay
            elements[item.id] = item.element
            overlay.update(frame: liveIconRect(for: item.frame, list: list, primaryHeight: primaryHeight), tint: tint(),
                           badge: resolvedBadge(url: item.url, reported: item.badge), plate: translucent ? plate : nil,
                           scale: followScale, instant: offScreen || justHidden.contains(item.url))
            overlay.beginLive(side: max(Settings.largeSize, Settings.tileSize), scale: followScale)
            justHidden.remove(item.url)
        }
        probe = nil // the Dock may have moved since: read it again on the next check
    }

    /// Apps hidden since the last time their overlay was shown. Their overlay appears at full strength,
    /// without a fade, like the old translucent icons.
    var justHidden: Set<URL> = []
    /// Apps hidden at the last refresh, to spot newly hidden ones.
    var lastHidden: Set<URL> = []

    /// Last badge each dimmed app's Dock item reported.
    var knownBadges: [URL: String] = [:]

    /// After an icon is dragged out of the Dock and dropped back, the Dock can stop reporting the
    /// badge it still draws, at the drop or some time later. So once that has happened to an app, a missing
    /// badge is ignored and the last one reported is kept, until the app is unhidden. For any other app a
    /// missing badge has really cleared, e.g. its messages were read on a phone.
    func resolvedBadge(url: URL, reported: String?) -> String? {
        if reported != nil || !draggedOut.contains(url) { knownBadges[url] = reported }
        return knownBadges[url]
    }

    /// Hidden apps whose item has been missing from the Dock since they were hidden.
    var draggedOut: Set<URL> = []

    func noteDragged(_ url: URL) {
        if draggedOut.insert(url).inserted { log("left the Dock: \(url.lastPathComponent)") }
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

    /// The space between two icons. Magnification and the Dock's size don't change it (measured on macOS 27.3 with
    /// 21–37 pt icons), but a macOS version might, so it's read from the Dock and not assumed. In a Dock with room to
    /// spare, icons are exactly the size in its settings, and the rest of an item is spacing. A full Dock draws them
    /// smaller by an unknown amount, so there the last spacing seen is used.
    static var spacing: CGFloat {
        get { UserDefaults.standard.object(forKey: "iconSpacing") as? CGFloat ?? 2 }
        set { UserDefaults.standard.set(newValue, forKey: "iconSpacing") }
    }
    /// A reading counts when it's the same twice, a second apart: the Dock's setting and its icons don't change at
    /// the same moment.
    var spacingSeen: (value: CGFloat, at: Date)?

    func learnSpacing(list: CGRect) {
        let value = restLength - Settings.tileSize
        guard let screen = screensAX.first(where: { $0.intersects(list) }), value > 0, value < 12 else { return spacingSeen = nil }
        let room = edge == .bottom ? screen.width - list.width : screen.height - list.height
        // A full Dock leaves 58 to 66 pt of the screen's width (measured on macOS 27.3). On the sides the menu bar takes
        // some of the height too, and how much is left wasn't measured, so be careful there.
        guard room > (edge == .bottom ? 68 : 160 + restLength) else { return spacingSeen = nil }
        guard let seen = spacingSeen, abs(seen.value - value) < 0.05 else { return spacingSeen = (value, Date()) }
        if seen.at.timeIntervalSinceNow < -1, abs(Self.spacing - value) > 0.05 {
            log("spacing \(Self.spacing) -> \(value)")
            Self.spacing = value
        }
    }

    /// The icon is a square. Along the Dock, it's centred in its item, which is the icon plus `spacing`.
    /// Inputs are AX (top-left origin); the result is Cocoa (bottom-left origin).
    func iconRect(for f: CGRect, list: CGRect, primaryHeight: CGFloat) -> NSRect {
        let along = edge == .bottom ? f.width : f.height
        let side = along - Self.spacing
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
        if !Settings.autohides { plate = nil } // out of date by the next time something is dimmed
        overlays.removeAll()
        elements.removeAll()
        positions.removeAll()
        bouncing.removeAll()
    }
}

// MARK: - Update prompts

/// dimsum has no Dock icon most of the time, so Sparkle asks background apps to opt in to
/// "gentle" reminders. A scheduled update alert brings the app forward so it isn't hidden behind
/// other windows.
extension Controller: SPUUpdaterDelegate {
    /// DIMSUM_FEED_URL points Sparkle at a different appcast, for testing updates before a release.
    func feedURLString(for updater: SPUUpdater) -> String? {
        ProcessInfo.processInfo.environment["DIMSUM_FEED_URL"]
    }
}

extension Controller: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if handleShowingUpdate && !state.userInitiated { NSApp.activate() }
    }
}

// MARK: - Settings view

final class SettingsModel: ObservableObject {
    unowned let controller: Controller
    @Published var enabled = true { didSet { controller.enabled = enabled; controller.refresh() } }
    @Published var opacity = 50 { didSet { Settings.opacity = CGFloat(opacity) / 100; controller.refresh() } }
    @Published var tint = 36 { didSet { Settings.tintWhite = CGFloat(tint) / 100; controller.refresh() } }
    @Published var translucent = true { didSet { Settings.translucent = translucent; controller.resetPlate() } }
    /// Whether dimsum has Screen Recording permission, which translucent icons need.
    @Published var canRecord = false
    @Published var openAtLogin = false
    /// Whether dimsum has Accessibility permission.
    @Published var trusted = true
    @Published var autoUpdate = true { didSet { controller.updaterController.updater.automaticallyChecksForUpdates = autoUpdate } }

    init(controller: Controller) { self.controller = controller }

    /// Picks up the current values each time the window opens.
    func reload() {
        enabled = controller.enabled
        translucent = Settings.translucent
        canRecord = DockCamera.allowed
        loadDimming()
        openAtLogin = SMAppService.mainApp.status == .enabled
        autoUpdate = controller.updaterController.updater.automaticallyChecksForUpdates
    }

    /// Picks up the opacity and tint for the current mode, and redraws the overlays with them.
    func loadDimming() {
        opacity = Int((Settings.opacity * 100).rounded())
        tint = Int((Settings.tintWhite * 100).rounded())
    }

    /// Whether the setup card has been finished or skipped.
    @Published var setupDone = UserDefaults.standard.bool(forKey: "setupDone") {
        didSet { UserDefaults.standard.set(setupDone, forKey: "setupDone") }
    }
    var needsSetup: Bool { !trusted || (!setupDone && translucent && !canRecord) }

    func updateCanRecord() {
        let now = DockCamera.allowed
        guard now != canRecord else { return }
        canRecord = now
        controller.resetPlate()
    }

    /// Asks for Screen Recording the first time dimsum runs, with the setup card in view to say what it's for.
    func offerToRecord() {
        updateCanRecord()
        guard !canRecord, Settings.translucent, !setupDone, !UserDefaults.standard.bool(forKey: "askedToRecord"),
              Permissions.pretendMissing.isEmpty else { return }
        UserDefaults.standard.set(true, forKey: "askedToRecord")
        controller.showSettings()
        CGRequestScreenCaptureAccess()
    }

    /// macOS asks once. After that it only opens System Settings, and the permission starts working when dimsum
    /// is reopened (macOS offers to do that).
    func askToRecord() {
        UserDefaults.standard.set(true, forKey: "askedToRecord")
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        canRecord = DockCamera.allowed
        controller.resetPlate()
    }

    func setOpenAtLogin(_ on: Bool) {
        controller.setLaunchAtLogin(on)
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.colorScheme) private var colorScheme

    private var status: String {
        guard model.trusted else { return "Needs permission" }
        return model.enabled ? "Active" : "Off"
    }

    /// Steps of 5%, set only when the step changes: each change redraws the real Dock's overlays.
    private var opacity: Binding<Double> {
        Binding(get: { Double(model.opacity) }, set: {
            let stepped = Int(($0 / 5).rounded()) * 5
            if stepped != model.opacity { model.opacity = stepped }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                if !model.needsSetup {
                    DockPreview(enabled: model.enabled, strength: model.translucent && model.canRecord ? Double(model.opacity) / 100 : nil,
                                tint: Color(white: Double(model.tint) / 100, opacity: Double(model.opacity) / 100))
                } else {
                    setupCard
                }
            }
            .padding(.horizontal, 20)
            Form {
                Section {
                    LabeledContent("Opacity") {
                        HStack(spacing: 10) {
                            Slider(value: opacity, in: 30...70) { Text("Opacity") }
                                .labelsHidden()
                                .frame(width: 180)
                            Text("\(model.opacity)%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                    Picker("Tint", selection: $model.tint) {
                        Text("Dark").tag(15)
                        Text("Default").tag(36)
                        Text("Light").tag(90)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.translucent && model.canRecord) // only used without translucent icons
                    Toggle(isOn: $model.translucent) {
                        Text("Translucent icons")
                        Text("Shows the Dock through hidden apps’ icons. Needs Screen Recording permission.")
                    }
                    if model.translucent, !model.canRecord {
                        Button("Allow Screen Recording…") { model.askToRecord() }
                    }
                } header: {
                    Text(colorScheme == .dark ? "Dark mode" : "Light mode")
                }
                .disabled(!model.enabled || !model.trusted)
                Section {
                    Toggle("Open at login", isOn: Binding(get: { model.openAtLogin },
                                                          set: { model.setOpenAtLogin($0) }))
                    Toggle("Check for updates automatically", isOn: $model.autoUpdate)
                } footer: {
                    Text("dimsum runs in the background. Reopen it for settings.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            footer
        }
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 60, height: 60)
                .padding(.horizontal, -6) // the icon file has a clear margin; line its edge up with the rest
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("dimsum").font(.title2.weight(.semibold))
                Text(status)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Enabled", isOn: $model.enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!model.trusted)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14) // 20 with the icon's clear margin, matching the sides
        .padding(.bottom, 16)
    }

    /// Takes the preview's place until the permissions are granted, or the optional one is skipped.
    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // "Device Control and Data Access" is macOS 27's name for the Accessibility permission.
            setupStep("Find your Dock icons", "Required. Turn on dimsum under Device Control and Data Access.", done: model.trusted) {
                Button("Allow…") { model.controller.openAccessibilitySettings() }.buttonStyle(.borderedProminent)
            }
            Divider()
            setupStep("Translucent icons", "Optional. Only these need Screen Recording. Without it, icons get a flat tint. "
                + "Reopen dimsum if you've already turned it on.", done: model.canRecord) {
                VStack {
                    Button("Allow…") { model.askToRecord() }
                    Button("Skip") { model.setupDone = true }.buttonStyle(.link)
                }
                .disabled(!model.trusted)
            }
        }
        .padding(14)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func setupStep(_ title: String, _ detail: String, done: Bool, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .secondary)
                .accessibilityLabel(done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if !done { action() }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Check for Updates…") { model.controller.checkForUpdates(nil) }
            Button("Done") { model.controller.closeSettings() } // leaves dimsum running
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }
}

/// A small Dock showing what the current settings look like: two of its apps are "hidden" and
/// dimmed the way the real overlays do it, with the tint cut to the icon's shape.
struct DockPreview: View {
    let enabled: Bool
    let strength: Double? // translucent icons; nil uses the tint
    let tint: Color

    private static let icons: [(image: NSImage, hidden: Bool)] = [
        ("com.apple.finder", false), ("com.apple.Safari", false), ("com.apple.mail", true),
        ("com.apple.iCal", false), ("com.apple.Notes", true), ("com.apple.Music", false),
    ].compactMap { id, hidden in
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .map { (NSWorkspace.shared.icon(forFile: $0.path), hidden) }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.icons.indices, id: \.self) { i in
                let icon = Image(nsImage: Self.icons[i].image).resizable()
                let dimmed = enabled && Self.icons[i].hidden
                icon
                    .overlay { tint.mask { icon }.opacity(dimmed && strength == nil ? 1 : 0) }
                    .opacity(dimmed ? 1 - (strength ?? 0) : 1)
                    .frame(width: 46, height: 46)
            }
        }
        .padding(7)
        .background { AquaBackdrop().clipShape(shelf) }
        .overlay { shelf.strokeBorder(.white.opacity(0.18)) }
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.16), value: enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview of dimmed Dock icons")
    }

    private var shelf: RoundedRectangle { RoundedRectangle(cornerRadius: 18, style: .continuous) }
}

/// Easter egg: the blue sweep of the first Mac OS X wallpaper, "Aqua Blue".
struct AquaBackdrop: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: [Color(red: 0.20, green: 0.42, blue: 0.75), Color(red: 0.36, green: 0.60, blue: 0.88),
                                  Color(red: 0.13, green: 0.32, blue: 0.64)]),
                startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            // Each curve is crisp along its top edge and fades out below it.
            func sweep(from y0: CGFloat, to y1: CGFloat, bend: CGFloat, opacity: Double) {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h * y0))
                path.addQuadCurve(to: CGPoint(x: w, y: h * y1), control: CGPoint(x: w * 0.5, y: h * bend))
                path.addLine(to: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: 0, y: h))
                path.closeSubpath()
                context.fill(path, with: .linearGradient(
                    Gradient(colors: [.white.opacity(opacity), .white.opacity(0)]),
                    startPoint: CGPoint(x: w * 0.5, y: 0), endPoint: CGPoint(x: w * 0.5, y: h)))
            }
            sweep(from: 0.75, to: 0.05, bend: -0.15, opacity: 0.30)
            sweep(from: 1.0, to: 0.45, bend: 0.1, opacity: 0.28)
        }
    }
}

// MARK: - Main

@main
enum Main {
    // NSApplication holds its delegate weakly, so keep the controller alive here.
    static var controller: Controller?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = Controller()
        Main.controller = controller
        app.delegate = controller // starts in applicationDidFinishLaunching
        app.run()
    }
}
