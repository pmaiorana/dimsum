// Spike: which Accessibility notifications does the Dock send?
// Registers for layout-related notifications on the Dock app, its list and every item,
// then logs what arrives. Re-registers on items when the list changes.
// Run: swift Spike/dock-notifications.swift [seconds]   (default 120)
import AppKit
import ApplicationServices

let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1])! : 120
guard AXIsProcessTrusted() else { print("Needs Accessibility permission."); exit(1) }
let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first!
let appEl = AXUIElementCreateApplication(dock.processIdentifier)
let start = Date()

func attr(_ el: AXUIElement, _ n: String) -> AnyObject? {
    var v: AnyObject?; return AXUIElementCopyAttributeValue(el, n as CFString, &v) == .success ? v : nil
}
func describe(_ el: AXUIElement) -> String {
    let role = attr(el, kAXRoleAttribute) as? String ?? "?"
    let title = attr(el, kAXTitleAttribute) as? String ?? ""
    return title.isEmpty ? role : "\(role) \"\(title)\""
}

let names = [
    kAXCreatedNotification, kAXUIElementDestroyedNotification, kAXMovedNotification, kAXResizedNotification,
    kAXTitleChangedNotification, kAXValueChangedNotification, kAXLayoutChangedNotification,
    kAXSelectedChildrenChangedNotification, kAXFocusedUIElementChangedNotification, kAXRowCountChangedNotification,
    "AXStatusLabelChanged", "AXChildrenChanged", "AXElementBusyChanged",
]

// C callbacks can't capture locals; route through static state.
enum State {
    static var start = Date()
    static var onCreated: () -> Void = {}
}
State.start = start
var observer: AXObserver?
let callback: AXObserverCallback = { _, el, name, _ in
    let t = Date().timeIntervalSince(State.start)
    print(String(format: "%7.2f  %@  %@", t, name as String, describe(el)))
    fflush(stdout)
    if (name as String) == kAXCreatedNotification || (name as String) == "AXChildrenChanged" { State.onCreated() }
}
guard AXObserverCreate(dock.processIdentifier, callback, &observer) == .success, let observer else {
    print("Couldn't create observer"); exit(1)
}
CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)

var supported: [String: Set<String>] = [:]
func register(_ el: AXUIElement, label: String) {
    for n in names {
        let err = AXObserverAddNotification(observer, el, n as CFString, nil)
        if err == .success || err == .notificationAlreadyRegistered { supported[label, default: []].insert(n) }
    }
}
func registerItems() {
    guard let list = (attr(appEl, kAXChildrenAttribute) as? [AXUIElement])?.first else { return }
    register(list, label: "list")
    for item in attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? [] { register(item, label: "item") }
}
State.onCreated = registerItems
register(appEl, label: "app")
registerItems()
for (label, set) in supported.sorted(by: { $0.key < $1.key }) {
    print("registered on \(label): \(set.sorted().joined(separator: ", "))")
}
print("Listening for \(Int(seconds)) s…")
fflush(stdout)
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { print("done"); exit(0) }
NSApplication.shared.run()
