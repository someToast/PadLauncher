import AppKit
import Foundation
import IOKit
import QuartzCore

// Global four-finger pinch-in detector built on the private MultitouchSupport
// framework. This is an "unsanctioned" API (used by BetterTouchTool, Multitouch,
// MiddleClick, etc.): it delivers raw trackpad contacts globally, on a background
// thread, with no Accessibility permission and regardless of the frontmost app.
//
// MultitouchSupport only *observes* — it does not suppress the system's own use of
// the gesture. To make the pinch open Tab Launcher instead of Launchpad, disable the
// Launchpad gesture in System Settings -> Trackpad -> More Gestures.

// MARK: - Reverse-engineered MultitouchSupport structs

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

// Canonical `Finger`/`MTTouch` layout (96 bytes). Stable across macOS releases to
// date. We only read `normalized.position`, but the full struct must be declared so
// the per-finger stride is correct when indexing the contact array.
private struct MTFinger {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var foo3: Int32
    var foo4: Int32
    var normalized: MTVector
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absolute: MTVector
    var zero2: Int32
    var zero3: Int32
    var density: Float
}

private typealias MTDeviceRef = UnsafeMutableRawPointer
// The contact array is passed as a raw pointer: `MTFinger` is a Swift struct and
// isn't representable in an `@convention(c)` signature, so we bind memory ourselves.
private typealias MTContactCallback = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
private typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
private typealias MTRegisterFn = @convention(c) (MTDeviceRef?, MTContactCallback) -> Void
private typealias MTStartFn = @convention(c) (MTDeviceRef?, Int32) -> Int32
private typealias MTStopFn = @convention(c) (MTDeviceRef?) -> Void
private typealias MTUnregisterFn = @convention(c) (MTDeviceRef?, MTContactCallback) -> Void
private typealias MTGetServiceFn = @convention(c) (MTDeviceRef?) -> io_service_t

// Non-capturing C callback: routes each contact frame to the active monitor.
private let pinchContactCallback: MTContactCallback = { _, contacts, numFingers, timestamp, _ in
    PinchGestureMonitor.active?.handleFrame(contacts: contacts, numFingers: Int(numFingers), timestamp: timestamp)
    return 0
}

/// Detects a deliberate four-finger pinch-in and calls `onPinch` on the main thread.
final class PinchGestureMonitor {
    /// The monitor currently receiving contact frames (only one is expected).
    fileprivate static weak var active: PinchGestureMonitor?

    /// Number of simultaneous fingers required for the gesture.
    var fingerCount = 4
    /// How much the fingers must converge (in normalized 0...1 trackpad units,
    /// measured as mean distance to the contact centroid) to count as a pinch-in.
    var pinchInThreshold: Float = 0.09
    /// Minimum seconds between two triggers.
    var cooldown: Double = 0.6

    /// Invoked on the main thread when a pinch-in is recognized.
    var onPinch: (() -> Void)?

    // MultitouchSupport entry points (nil if the framework failed to load).
    private var handle: UnsafeMutableRawPointer?
    private var registerFn: MTRegisterFn?
    private var startFn: MTStartFn?
    private var stopFn: MTStopFn?
    private var unregisterFn: MTUnregisterFn?
    private var createListFn: MTDeviceCreateListFn?
    private var getServiceFn: MTGetServiceFn?

    // Registration state — main thread only.
    //
    // `MTDeviceCreateList` returns a *new* object for the same physical trackpad on every
    // call, so pointers can't be used to recognise a device; the driver's IORegistry entry ID
    // can. Every started device costs a thread and a driver connection, and the driver only
    // feeds a limited number of listeners, so each one MUST be stopped before it's replaced.
    private var deviceList: CFArray?            // owns the objects in `devices`
    private var devices: [MTDeviceRef] = []
    private var registeredIDs: Set<UInt64> = []
    private var rearmObservers: [NSObjectProtocol] = []
    private var healthTimer: Timer?
    private var notificationPort: IONotificationPortRef?
    private var matchIterators: [io_iterator_t] = []

    // Detection state — written on MultitouchSupport callback threads, guarded by `lock`.
    private let lock = NSLock()
    private var tracking = false
    private var referenceSpread: Float = 0
    private var lastFireTime: Double = 0
    private var frameCount: UInt64 = 0
    private var frameCountAtLastCheck: UInt64 = 0

    func start() {
        guard handle == nil else { return }

        guard let handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else {
            PadLog.log("PinchMonitor: failed to load MultitouchSupport")
            return
        }
        self.handle = handle

        registerFn = symbol("MTRegisterContactFrameCallback", MTRegisterFn.self)
        unregisterFn = symbol("MTUnregisterContactFrameCallback", MTUnregisterFn.self)
        startFn = symbol("MTDeviceStart", MTStartFn.self)
        stopFn = symbol("MTDeviceStop", MTStopFn.self)
        createListFn = symbol("MTDeviceCreateList", MTDeviceCreateListFn.self)
        getServiceFn = symbol("MTDeviceGetService", MTGetServiceFn.self)

        // Without stop/unregister we'd leak a listener on each re-arm, so require them all.
        guard registerFn != nil, unregisterFn != nil, startFn != nil, stopFn != nil, createListFn != nil else {
            PadLog.log("PinchMonitor: missing MultitouchSupport symbols")
            return
        }

        PinchGestureMonitor.active = self
        registerDevices(reason: "start")
        observeTrackpadConnections()
        observeWakeEvents()

        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.checkHealth() }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    /// Replaces the current registrations with fresh ones for the trackpads present now.
    private func registerDevices(reason: String) {
        unregisterDevices()
        guard let register = registerFn, let start = startFn,
              let list = createListFn?()?.takeRetainedValue() else {
            PadLog.log("PinchMonitor: no device list (\(reason))")
            return
        }

        deviceList = list
        var failures = 0
        for index in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = MTDeviceRef(mutating: raw)
            register(device, pinchContactCallback)
            if start(device, 0) != 0 { failures += 1 }
            devices.append(device)
            if let service = getServiceFn?(device), let id = Self.registryID(of: service) {
                registeredIDs.insert(id)
            }
        }
        PadLog.log("PinchMonitor: listening to \(devices.count) trackpad(s) (\(reason))"
                   + (failures > 0 ? ", \(failures) failed to start" : ""))
    }

    private func unregisterDevices() {
        for device in devices {
            unregisterFn?(device, pinchContactCallback)
            stopFn?(device)
        }
        devices.removeAll()
        registeredIDs.removeAll()
        deviceList = nil // releases the devices, only after they've been stopped
        lock.withLock { tracking = false }
    }

    /// Re-registers the trackpad. Leak-free, so it's safe to call as often as needed.
    func rearm(reason: String = "manual") {
        guard handle != nil else { return }
        registerDevices(reason: reason)
    }

    /// Catch-all for anything the notifications miss. Does nothing while all is well.
    private func checkHealth() {
        let present = Self.presentTrackpadIDs()
        if present != registeredIDs {
            rearm(reason: "trackpad set changed")
            return
        }
        // The pointer moved but no contact frames arrived: either another pointing device is
        // in use (re-arming is then harmless) or delivery silently stopped.
        let frames = lock.withLock { frameCount }
        let silent = frames == frameCountAtLastCheck
        frameCountAtLastCheck = frames
        let sinceMove = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        if silent, !present.isEmpty, sinceMove < 25 {
            rearm(reason: "pointer moving but no trackpad frames")
        }
    }

    private static func registryID(of service: io_service_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private static func presentTrackpadIDs() -> Set<UInt64> {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ids: Set<UInt64> = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            if let id = registryID(of: service) { ids.insert(id) }
            IOObjectRelease(service)
        }
        return ids
    }

    /// Asks the driver to tell us when a trackpad appears or goes away. A Bluetooth trackpad
    /// often reconnects well after the wake notification, so wake alone isn't enough.
    private func observeTrackpadConnections() {
        guard notificationPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notificationPort = port
        IONotificationPortSetDispatchQueue(port, .main)

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            PinchGestureMonitor.drain(iterator) // required to re-arm the notification
            guard let context else { return }
            let monitor = Unmanaged<PinchGestureMonitor>.fromOpaque(context).takeUnretainedValue()
            // Let the multitouch stack finish setting up before listening.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak monitor] in
                guard let monitor, PinchGestureMonitor.presentTrackpadIDs() != monitor.registeredIDs else { return }
                monitor.rearm(reason: "trackpad connected or disconnected")
            }
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, type, IOServiceMatching("AppleMultitouchDevice"),
                                                callback, context, &iterator) == KERN_SUCCESS {
                Self.drain(iterator)
                matchIterators.append(iterator)
            }
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    /// Re-arm after wake or session activation, once the multitouch stack has settled.
    private func observeWakeEvents() {
        guard rearmObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.rearm(reason: "wake") }
            }
            rearmObservers.append(token)
        }
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil

        let center = NSWorkspace.shared.notificationCenter
        for token in rearmObservers { center.removeObserver(token) }
        rearmObservers.removeAll()

        for iterator in matchIterators { IOObjectRelease(iterator) }
        matchIterators.removeAll()
        if let notificationPort { IONotificationPortDestroy(notificationPort) }
        notificationPort = nil

        unregisterDevices()
        if PinchGestureMonitor.active === self {
            PinchGestureMonitor.active = nil
        }
        // The framework is deliberately left loaded: its threads may still be unwinding.
        handle = nil
    }

    deinit {
        stop()
    }

    private func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    // Called on a MultitouchSupport background thread (one per trackpad).
    fileprivate func handleFrame(contacts: UnsafeMutableRawPointer?, numFingers: Int, timestamp: Double) {
        lock.lock()
        defer { lock.unlock() }
        frameCount &+= 1
        guard numFingers == fingerCount, let contacts else {
            tracking = false
            return
        }
        let fingers = contacts.bindMemory(to: MTFinger.self, capacity: numFingers)

        var centerX: Float = 0
        var centerY: Float = 0
        for i in 0..<numFingers {
            centerX += fingers[i].normalized.position.x
            centerY += fingers[i].normalized.position.y
        }
        let n = Float(numFingers)
        centerX /= n
        centerY /= n

        var spread: Float = 0
        for i in 0..<numFingers {
            let dx = fingers[i].normalized.position.x - centerX
            let dy = fingers[i].normalized.position.y - centerY
            spread += (dx * dx + dy * dy).squareRoot()
        }
        spread /= n

        if !tracking {
            tracking = true
            referenceSpread = spread
            return
        }

        // Track the widest spread so a pinch from any starting openness registers.
        if spread > referenceSpread {
            referenceSpread = spread
        }

        if referenceSpread - spread >= pinchInThreshold, timestamp - lastFireTime > cooldown {
            lastFireTime = timestamp
            tracking = false // require fingers to re-open before the next trigger
            PadLog.log("PinchMonitor: pinch recognised")
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.onPinch?()
                }
            }
        }
    }
}
