// Spike: print the Dock's accessibility tree to confirm icon positions are exposed.
// Run: swift Spike/dock-ax.swift
import AppKit
import ApplicationServices

let trusted = AXIsProcessTrustedWithOptions(
    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
print("Accessibility trusted: \(trusted)")
guard trusted else {
    print("Grant Accessibility to your terminal app in System Settings, then rerun.")
    exit(1)
}

guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
    print("Dock not running"); exit(1)
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func point(_ v: AnyObject?) -> CGPoint? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
}

func size(_ v: AnyObject?) -> CGSize? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
}

let hiddenURLs = Set(NSWorkspace.shared.runningApplications.filter(\.isHidden).compactMap(\.bundleURL))

func dump(_ el: AXUIElement, depth: Int) {
    let role = attr(el, kAXRoleAttribute) as? String ?? "?"
    let subrole = attr(el, kAXSubroleAttribute) as? String ?? ""
    let title = attr(el, kAXTitleAttribute) as? String ?? ""
    let url = attr(el, kAXURLAttribute) as? URL
    let running = attr(el, "AXIsApplicationRunning") as? Bool
    let pos = point(attr(el, kAXPositionAttribute))
    let sz = size(attr(el, kAXSizeAttribute))

    var line = String(repeating: "  ", count: depth) + "\(role)"
    if !subrole.isEmpty { line += " [\(subrole)]" }
    if !title.isEmpty { line += " \"\(title)\"" }
    if let pos, let sz { line += " @(\(Int(pos.x)),\(Int(pos.y))) \(Int(sz.width))x\(Int(sz.height))" }
    if let running { line += running ? " running" : "" }
    if let url, hiddenURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) { line += " HIDDEN" }
    print(line)

    for child in (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
        dump(child, depth: depth + 1)
    }
}

dump(AXUIElementCreateApplication(dock.processIdentifier), depth: 0)
print("\nHidden apps: \(hiddenURLs.map(\.lastPathComponent).sorted())")
