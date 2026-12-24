// dock-on-desktop: asks the library inside the Dock (dock-hold.m) to keep the
// Dock revealed while no windows are visible. Purely event-driven: no polling.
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

let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

func symbol<T>(_ name: String, as type: T.Type) -> T {
    guard let pointer = dlsym(skyLight, name) else { giveUp("\(name) is not available on this macOS version") }
    return unsafeBitCast(pointer, to: type)
}

let registerNotify = symbol("SLSRegisterNotifyProc", as: RegisterNotify.self)
let connection = symbol("SLSMainConnectionID", as: ConnectionID.self)()
let requestWindows = symbol("SLSRequestNotificationsForWindows", as: RequestWindows.self)

// WindowServer events
let windowShown: UInt32 = 815, windowHidden: UInt32 = 816
let windowCreated: UInt32 = 1325, windowDestroyed: UInt32 = 1326

// MARK: Window state

/// Windows we asked WindowServer about. Hidden and minimized ones stay here, so their return is noticed.
var tracked = Set<UInt32>()

func hasVisibleWindow() -> Bool {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []

    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &displays, &count)
    let screens = displays.prefix(Int(count)).map(CGDisplayBounds)

    var found = false
    var ids = tracked
    for window in windows {
        guard window[kCGWindowLayer as String] as? Int == 0,
              onlyOwner == nil || window[kCGWindowOwnerName as String] as? String == onlyOwner,
              let id = window[kCGWindowNumber as String] as? UInt32,
              let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
        ids.insert(id)
        // Skip invisible helper windows and ones parked off screen.
        let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
        found = found || alpha > 0.05 && screens.contains {
            let part = $0.intersection(bounds)
            return part.width >= 40 && part.height >= 40
        }
    }
    if ids != tracked {
        tracked = ids
        _ = requestWindows(connection, Array(ids), Int32(ids.count))
    }
    return found
}

// MARK: Talking to the Dock

let prefix = "user.uid.\(getuid()).dock-on-desktop."
var holdToken: Int32 = 0, readyToken: Int32 = 0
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

func update() { hold(!hasVisibleWindow()) }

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
    stateChanged()
}
for event in [windowShown, windowHidden, windowCreated, windowDestroyed] {
    _ = registerNotify(onWindowEvent, event, nil)
}

for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
             NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
             NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
    NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in stateChanged() }
}
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                       object: nil, queue: .main) { _ in stateChanged() }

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
