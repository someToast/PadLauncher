import AppKit
import Darwin

/// Reads/writes the macOS four-finger pinch trackpad setting and can log the user out
/// so the change takes effect.
enum PinchGestureSetup {
    static let key = "TrackpadFourFingerPinchGesture"
    static let domains = [
        "com.apple.AppleMultitouchTrackpad",              // built-in trackpad
        "com.apple.driver.AppleBluetoothMultitouch.trackpad" // Magic Trackpad
    ]

    /// True when the pinch is turned off (0) everywhere it's configured. A domain with no
    /// value means that gesture is still on by default, so we offer to disable it.
    static var isDisabled: Bool {
        var sawValue = false
        for domain in domains {
            if let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Int {
                sawValue = true
                if value != 0 { return false }
            }
        }
        return sawValue
    }

    static func disable() {
        for domain in domains {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            task.arguments = ["write", domain, key, "-int", "0"]
            try? task.run()
            task.waitUntilExit()
        }
    }

    static func logOut() {
        // «event aevtrlgo» is reallyLogOut — logs out immediately (we've already confirmed).
        let script = NSAppleScript(source: "tell application \"loginwindow\" to «event aevtrlgo»")
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = LauncherStore()
    private var launcherController: FloatingLauncherController?
    private var pinchMonitor: PinchGestureMonitor?
    private var statusItem: NSStatusItem?
    private var finderIPC: FinderIPCServer?
    private var activityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashReporter.install()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        PadLog.log("launch: didFinishLaunching (v\(version), pid \(ProcessInfo.processInfo.processIdentifier))")

        // Single-instance: if an older copy is already running (login item + LaunchAgent both
        // fired, or a stale instance), defer to it so two monitors / status items don't fight.
        if AppResilience.anOlderInstanceIsRunning() {
            PadLog.log("launch: an older instance is already running — exiting this copy")
            exit(0)
        }

        // Stay resident: prevent App Nap from throttling/suspending the pinch monitor, and log
        // clean exits so an abnormal disappearance is distinguishable from a normal quit.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Monitoring the trackpad for the summon gesture")
        ProcessInfo.processInfo.disableSuddenTermination()
        atexit { PadLog.logSync("exit: process exiting normally (atexit)") }

        // Self-heal: a KeepAlive LaunchAgent relaunches us within seconds if we ever die.
        LaunchAgent.installIfNeeded()

        // Accessory app: no Dock icon and no menu bar. The launcher stays hidden
        // until a four-finger pinch (or a global hotkey) reveals it.
        NSApp.setActivationPolicy(.accessory)

        // Accessory apps don't always resolve their bundle icon (e.g. for the About
        // panel); set it explicitly from the compiled AppIcon.
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }

        let controller = FloatingLauncherController(store: store)
        launcherController = controller
        makeStatusItem()

        // The four-finger pinch is the only way to summon the launcher — no global hotkeys.
        let pinch = PinchGestureMonitor()
        pinch.onPinch = { [weak controller] in
            controller?.togglePresentation()
        }
        pinch.start()
        pinchMonitor = pinch

        startFinderIPC()
        MainThreadWatchdog.start()

        // On first run, offer to free up the OS four-finger pinch (unless already done or
        // previously declined). Deferred so launch finishes before the modal appears.
        DispatchQueue.main.async { [weak self] in
            self?.maybeOfferPinchSetup()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        PadLog.log("exit: applicationWillTerminate")
        store.save()
        pinchMonitor?.stop()
        if let activityToken { ProcessInfo.processInfo.endActivity(activityToken) }
    }

    /// Serves the Finder extension over a Mach message port: it answers with the current
    /// tabs and applies "add" requests. No files or App Group container are touched, so
    /// macOS never raises the "access data from other apps" prompt.
    private func startFinderIPC() {
        finderIPC = FinderIPCServer(
            tabsProvider: { [store] in store.tabs.map { .init(id: $0.id.uuidString, name: $0.title) } },
            addHandler: { [weak self] request in
                guard let self, let tabID = UUID(uuidString: request.tabID) else { return }
                for path in request.paths {
                    self.store.add(url: URL(fileURLWithPath: path), to: tabID)
                }
            }
        )
        finderIPC?.start()
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = NSImage(systemSymbolName: "square.grid.3x2", accessibilityDescription: "Pad Launcher") {
            item.button?.image = image
        } else {
            item.button?.title = "Tabs"
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "About Pad Launcher", action: #selector(showAbout), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Show Launcher", action: #selector(showLauncher), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Hide Launcher", action: #selector(hideLauncher), keyEquivalent: ""))
        // Manual fallback: re-register the trackpad if the pinch ever stops responding
        // (the monitor also re-arms itself automatically on wake / session change).
        menu.addItem(NSMenuItem(title: "Re-arm Pinch", action: #selector(rearmPinch), keyEquivalent: ""))
        // Available while the OS pinch is still enabled — the way back after "Not Now".
        if !PinchGestureSetup.isDisabled {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Free Up Four-finger Pinch…", action: #selector(freeUpPinch), keyEquivalent: ""))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Pad Launcher", action: #selector(quit), keyEquivalent: "q"))
        item.menu = menu

        statusItem = item
    }

    private func maybeOfferPinchSetup() {
        guard !PinchGestureSetup.isDisabled,
              !UserDefaults.standard.bool(forKey: "declinedPinchSetup") else { return }
        presentPinchOffer()
    }

    @objc private func freeUpPinch() {
        presentPinchOffer()
    }

    private func presentPinchOffer() {
        let alert = NSAlert()
        alert.messageText = "Free up the four-finger pinch for Pad Launcher?"
        alert.informativeText = """
        Pad Launcher opens when you pinch four fingers together on the trackpad. Right now macOS uses that same gesture to open Spotlight, so both will happen at once.

        Pad Launcher can turn off the system's four-finger pinch for you. This changes a Trackpad setting that only takes effect after you log out and back in.

        Save your work first — logging out will quit all your open apps. You can skip this and do it yourself later; Pad Launcher still works either way, the pinch will just also open Spotlight.
        """
        alert.addButton(withTitle: "Disable & Log Out…")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)

        if alert.runModal() == .alertFirstButtonReturn {
            confirmAndLogOut()
        } else {
            UserDefaults.standard.set(true, forKey: "declinedPinchSetup")
        }
    }

    private func confirmAndLogOut() {
        let alert = NSAlert()
        alert.messageText = "Log out now?"
        alert.informativeText = """
        Pad Launcher will turn off the four-finger pinch and log you out immediately. Any unsaved changes in open apps will be lost.

        If logging out doesn't start on its own, just log out manually (Apple menu → Log Out) — the setting is already saved and will take effect at your next login.
        """
        alert.addButton(withTitle: "Log Out Now")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.save()
        PinchGestureSetup.disable()
        PinchGestureSetup.logOut()
    }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        // Credits appear above the copyright line in the standard panel, so the byline
        // goes here and "RIP Launchpad…" is the copyright (set in Info.plist).
        let credits = NSAttributedString(
            string: "Rob Marquardt 2026",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        )
        // Shows "Version 1.0" (empty `.version` omits the build number in parens).
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "Pad Launcher",
            .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
            .version: "",
            .credits: credits
        ]
        // Pass the icon explicitly (the panel otherwise caches a generic one in dev).
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            options[NSApplication.AboutPanelOptionKey(rawValue: "ApplicationIcon")] = icon
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    @objc private func showLauncher() {
        launcherController?.present()
    }

    @objc private func hideLauncher() {
        launcherController?.dismiss()
    }

    @objc private func rearmPinch() {
        pinchMonitor?.rearm()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

/// Hosts the Mach message port the Finder extension talks to. Pure in-memory IPC — no
/// files, no App Group container access — so it never triggers a TCC data-access prompt.
@MainActor
final class FinderIPCServer {
    private let tabsProvider: @MainActor () -> [PadLauncherShared.TabSnapshot]
    private let addHandler: @MainActor (PadLauncherShared.AddRequest) -> Void
    private var port: CFMessagePort?

    init(tabsProvider: @escaping @MainActor () -> [PadLauncherShared.TabSnapshot],
         addHandler: @escaping @MainActor (PadLauncherShared.AddRequest) -> Void) {
        self.tabsProvider = tabsProvider
        self.addHandler = addHandler
    }

    func start() {
        var context = CFMessagePortContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        // The callback is a C function pointer, so it must not capture; it recovers `self`
        // from the context `info` pointer. The port's run-loop source runs it on the main
        // thread, where touching the store and MainActor state is safe.
        let callback: CFMessagePortCallBack = { _, msgid, data, info in
            guard let info else { return nil }
            let server = Unmanaged<FinderIPCServer>.fromOpaque(info).takeUnretainedValue()
            return MainActor.assumeIsolated { server.handle(msgid: msgid, data: data) }
        }
        guard let port = CFMessagePortCreateLocal(nil, PadLauncherShared.portName, callback, &context, nil) else {
            return
        }
        self.port = port
        if let source = CFMessagePortCreateRunLoopSource(nil, port, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func handle(msgid: Int32, data: CFData?) -> Unmanaged<CFData>? {
        switch PadLauncherShared.Message(rawValue: msgid) {
        case .getTabs:
            guard let encoded = try? JSONEncoder().encode(tabsProvider()) else { return nil }
            return Unmanaged.passRetained(encoded as CFData)
        case .addItems:
            if let data = data as Data?,
               let request = try? JSONDecoder().decode(PadLauncherShared.AddRequest.self, from: data) {
                addHandler(request)
            }
            return nil
        case .none:
            return nil
        }
    }
}

// MARK: - Resilience helpers

/// Appends diagnostic lines to ~/Library/Logs/PadLauncher.log so an abnormal disappearance
/// leaves a trail (crash reports are unreliable here — the folder is size-capped and was being
/// flooded by an unrelated crash-looping system daemon).
enum PadLog {
    static let fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/PadLauncher.log")

    private static let queue = DispatchQueue(label: "com.toastbucket.PadLauncher.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func line(_ message: String) -> String {
        "\(formatter.string(from: Date())) \(message)\n"
    }

    static func log(_ message: String) {
        let text = line(message)
        queue.async { append(text) }
    }

    /// Synchronous write for contexts that may be about to exit (uncaught exception, atexit).
    static func logSync(_ message: String) {
        append(line(message))
    }

    private static func append(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL)
        }
    }
}

/// File descriptor the signal handlers write to (opened once, append mode).
private var crashLogFD: Int32 = -1

/// Async-signal-safe write of a compile-time-constant marker (no allocation).
private func writeCrashMarker(_ marker: StaticString) {
    guard crashLogFD >= 0 else { return }
    marker.withUTF8Buffer { buffer in _ = write(crashLogFD, buffer.baseAddress, buffer.count) }
}

/// Captures crashes that never produce (or lose) a system crash report: Objective-C/Swift
/// uncaught exceptions with full context, and fatal POSIX signals with a last-breath marker.
enum CrashReporter {
    static func install() {
        crashLogFD = open(PadLog.fileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)

        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n")
            PadLog.logSync("CRASH: uncaught \(exception.name.rawValue): \(exception.reason ?? "")\n\(stack)")
        }

        // Each handler is hardcoded per signal: a C function pointer can't capture the signal
        // number, and only StaticString writes are safe here. Restore default + re-raise so a
        // normal crash report is still produced when the system can.
        signal(SIGSEGV) { _ in writeCrashMarker("\n*** CRASH: SIGSEGV ***\n"); signal(SIGSEGV, SIG_DFL); raise(SIGSEGV) }
        signal(SIGABRT) { _ in writeCrashMarker("\n*** CRASH: SIGABRT ***\n"); signal(SIGABRT, SIG_DFL); raise(SIGABRT) }
        signal(SIGILL)  { _ in writeCrashMarker("\n*** CRASH: SIGILL ***\n");  signal(SIGILL,  SIG_DFL); raise(SIGILL) }
        signal(SIGBUS)  { _ in writeCrashMarker("\n*** CRASH: SIGBUS ***\n");  signal(SIGBUS,  SIG_DFL); raise(SIGBUS) }
        signal(SIGFPE)  { _ in writeCrashMarker("\n*** CRASH: SIGFPE ***\n");  signal(SIGFPE,  SIG_DFL); raise(SIGFPE) }
        signal(SIGTRAP) { _ in writeCrashMarker("\n*** CRASH: SIGTRAP ***\n"); signal(SIGTRAP, SIG_DFL); raise(SIGTRAP) }
    }
}

/// Logs when the main thread stops responding (menu bar item and launcher frozen) and for how
/// long, so a frozen app can be told apart from a pinch that simply isn't being detected.
enum MainThreadWatchdog {
    private static let queue = DispatchQueue(label: "com.toastbucket.PadLauncher.watchdog", qos: .utility)
    private static var timer: DispatchSourceTimer?
    private static var pingSent: DispatchTime? // non-nil while a ping is unanswered
    private static var reported = false

    static func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler {
            if let sent = pingSent {
                if !reported, elapsed(since: sent) >= 2 {
                    reported = true
                    PadLog.log("Watchdog: main thread is not responding")
                }
                return
            }
            let sent = DispatchTime.now()
            pingSent = sent
            DispatchQueue.main.async {
                queue.async {
                    if reported {
                        PadLog.log("Watchdog: main thread recovered after \(String(format: "%.1f", elapsed(since: sent)))s")
                    }
                    reported = false
                    pingSent = nil
                }
            }
        }
        timer.resume()
        self.timer = timer
    }

    // DispatchTime doesn't advance during system sleep, so sleeping isn't reported as a hang.
    private static func elapsed(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }
}

/// Installs and maintains a per-user KeepAlive LaunchAgent so macOS relaunches the app within
/// seconds if it ever exits abnormally. `SuccessfulExit = false` means a clean user Quit is
/// respected (not relaunched), while a crash or kill is.
enum LaunchAgent {
    static let label = "com.toastbucket.PadLauncher"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func installIfNeeded() {
        guard let exec = Bundle.main.executablePath else { return }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exec],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua"
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        let url = plistURL
        if let existing = try? Data(contentsOf: url), existing == data { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            PadLog.log("LaunchAgent: wrote \(url.path) (exec \(exec))")
        } catch {
            PadLog.log("LaunchAgent: install failed: \(error)")
        }
    }
}

enum AppResilience {
    /// True if another instance of this app launched before us (earlier launch date, or equal
    /// date and a lower pid). Lets the newer copy step aside deterministically.
    static func anOlderInstanceIsRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        let myPID = me.processIdentifier
        let myStart = me.launchDate ?? Date()
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        where app.processIdentifier != myPID {
            let theirStart = app.launchDate ?? Date.distantPast
            if theirStart < myStart { return true }
            if theirStart == myStart && app.processIdentifier < myPID { return true }
        }
        return false
    }
}
