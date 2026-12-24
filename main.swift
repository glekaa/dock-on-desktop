// dock-on-desktop: asks the library inside the Dock (dock-hold.m) to keep the
// Dock revealed while no window reaches into its place. Purely event-driven: no polling.
//
//   --log                print decisions
//   --only-owner NAME    consider only windows of this process (for testing)
import AppKit
import notify

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let onlyOwner = args.firstIndex(of: "--only-owner").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }

func log(_ message: String) {
    if args.contains("--log") { print(String(format: "%.3f", Date().timeIntervalSince1970), message) }
}

/// A clean exit: launchd does not restart us, and the Dock goes on auto-hiding as usual.
func giveUp(_ reason: String) -> Never {
    fputs("dock-on-desktop: \(reason)\n", stderr)
    exit(0)
}

// MARK: Private API, resolved at runtime

typealias NotifyHandler = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
typealias RegisterNotify = @convention(c) (NotifyHandler, UInt32, UnsafeMutableRawPointer?) -> Int32
typealias ConnectionID = @convention(c) () -> Int32
typealias RequestWindows = @convention(c) (Int32, UnsafePointer<UInt32>, Int32) -> Int32
typealias WindowBounds = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
typealias DockRect = @convention(c) (Int32, UnsafeMutablePointer<CGRect>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32

let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

func symbol<T>(_ name: String, as type: T.Type) -> T {
    guard let pointer = dlsym(skyLight, name) else { giveUp("\(name) is not available on this macOS version") }
    return unsafeBitCast(pointer, to: type)
}

let registerNotify = symbol("SLSRegisterNotifyProc", as: RegisterNotify.self)
let connection = symbol("SLSMainConnectionID", as: ConnectionID.self)()
let requestWindows = symbol("SLSRequestNotificationsForWindows", as: RequestWindows.self)
let getWindowBounds = symbol("SLSGetWindowBounds", as: WindowBounds.self)
let getDockRect = symbol("SLSGetDockRectWithOrientation", as: DockRect.self)

// WindowServer events
let windowMoved: UInt32 = 806, windowResized: UInt32 = 807
let windowShown: UInt32 = 815, windowHidden: UInt32 = 816
let windowCreated: UInt32 = 1325, windowDestroyed: UInt32 = 1326

// MARK: The Dock's place

let prefix = "user.uid.\(getuid()).dock-on-desktop."
var holdToken: Int32 = 0, readyToken: Int32 = 0, insetToken: Int32 = 0

/// Where the Dock is when shown. Null until the library reports the inset.
var dockArea = CGRect.null

/// With auto-hide on, the system reports only the Dock's extent along the screen edge;
/// how far it reaches into the screen comes from the library.
func updateDockArea() {
    var inset: UInt64 = 0, edge = CGRect.zero, reason: Int32 = 0, orientation: Int32 = 0
    notify_get_state(insetToken, &inset)
    guard inset > 0, getDockRect(connection, &edge, &reason, &orientation) == 0 else {
        dockArea = .null
        return
    }
    let depth = CGFloat(inset)
    switch orientation {
    case 3: dockArea = CGRect(x: edge.minX, y: edge.minY, width: depth, height: edge.height) // left
    case 4: dockArea = CGRect(x: edge.maxX - depth, y: edge.minY, width: depth, height: edge.height) // right
    default: dockArea = CGRect(x: edge.minX, y: edge.maxY - depth, width: edge.width, height: depth)
    }
}

func coversDock(_ bounds: CGRect) -> Bool {
    let part = bounds.intersection(dockArea)
    // Tiny windows are invisible helpers.
    return part.width > 1 && part.height > 1 && bounds.width >= 40 && bounds.height >= 40
}

// MARK: Window state

/// Windows we asked WindowServer about. Hidden and minimized ones stay here, so their return is noticed.
var tracked = Set<UInt32>()
/// Visible windows that reached into the Dock's place at the last check.
var covering = Set<UInt32>()

func checkWindows() {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []

    covering.removeAll()
    var ids = tracked
    for window in windows {
        guard window[kCGWindowLayer as String] as? Int == 0,
              onlyOwner == nil || window[kCGWindowOwnerName as String] as? String == onlyOwner,
              let id = window[kCGWindowNumber as String] as? UInt32,
              let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
        ids.insert(id)
        let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
        if alpha > 0.05, coversDock(bounds) { covering.insert(id) }
    }
    if ids != tracked {
        tracked = ids
        _ = requestWindows(connection, Array(ids), Int32(ids.count))
    }
}

// MARK: Talking to the Dock

notify_register_check(prefix + "hold", &holdToken)

var held: Bool?

func hold(_ hold: Bool) {
    guard held != hold else { return }
    held = hold
    log(hold ? "HOLD dock" : "RELEASE dock")
    notify_set_state(holdToken, hold ? UInt64(getpid()) : 0)
    notify_post(prefix + "hold")
}

let reloadRequest = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/dock-on-desktop/reload").path
var dockExit: DispatchSourceProcess?
var loadTimeout: DispatchWorkItem?

/// The privileged launchd job watches this file and restarts the Dock with the library, once per request.
func loadLibrary() {
    log("requesting the library")
    // Only the timestamp: truncating and writing would count as two requests.
    guard utimes(reloadRequest, nil) == 0 else { giveUp("\(reloadRequest) is missing") }
    let timeout = DispatchWorkItem { giveUp("the Dock did not load the library (is SIP on again?)") }
    loadTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: timeout)
}

func dockIsReady() {
    var pid: UInt64 = 0
    notify_get_state(readyToken, &pid)
    log("library ready in Dock \(pid)")
    loadTimeout?.cancel()
    let started = DispatchTime.now()
    let source = DispatchSource.makeProcessSource(identifier: pid_t(pid), eventMask: .exit, queue: .main)
    source.setEventHandler {
        source.cancel()
        // Never keep reloading into a Dock that might be crashing because of us.
        if DispatchTime.now() < started + 30 { giveUp("the Dock quit right after loading the library") }
        loadLibrary()
    }
    dockExit = source
    source.resume()
}

notify_register_dispatch(prefix + "ready", &readyToken, .main) { _ in dockIsReady() }

// MARK: Decisions

var recheckScheduled = false
var settledCheck: DispatchWorkItem?

func update() {
    updateDockArea()
    checkWindows()
    hold(!dockArea.isNull && covering.isEmpty)
}

/// Reacts at once. Events come in bursts, so the rest of a burst shares one more check; the last
/// one, after things settle, catches windows that fade in or move without an event.
func stateChanged() {
    if !recheckScheduled {
        recheckScheduled = true
        update()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            recheckScheduled = false
            update()
        }
    }
    settledCheck?.cancel()
    let work = DispatchWorkItem(block: update)
    settledCheck = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
}

// MARK: Event sources

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let onWindowEvent: NotifyHandler = { event, data, length, _ in
    if event == windowDestroyed, let data, length >= 12 {
        tracked.remove(data.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
    }
    if event == windowMoved || event == windowResized {
        // Dragging sends one of these per frame, so look at this window alone and
        // go on only when it reaches or leaves the Dock's place.
        guard let data, length >= 4 else { return }
        let id = data.loadUnaligned(as: UInt32.self)
        var bounds = CGRect.zero
        guard getWindowBounds(connection, id, &bounds) == 0, coversDock(bounds) != covering.contains(id) else { return }
    }
    stateChanged()
}
for event in [windowMoved, windowResized, windowShown, windowHidden, windowCreated, windowDestroyed] {
    _ = registerNotify(onWindowEvent, event, nil)
}

for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
             NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
             NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
    NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in stateChanged() }
}
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                       object: nil, queue: .main) { _ in stateChanged() }

// The Dock grew, shrank, or moved to another edge or display.
notify_register_dispatch(prefix + "inset", &insetToken, .main) { _ in stateChanged() }

// Release the Dock when stopped.
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminate.setEventHandler {
    hold(false)
    exit(0)
}
terminate.resume()

var loadedInto: UInt64 = 0
notify_get_state(readyToken, &loadedInto)
let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
if let dock, loadedInto == UInt64(dock.processIdentifier) { dockIsReady() } else { loadLibrary() }

stateChanged()
app.run()
