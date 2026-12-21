#if os(macOS)
import AppKit
import ApplicationServices
import WaidCore

/// Reports when what is in front may have changed, so the daemon can sample at
/// the moment of a switch instead of up to one heartbeat later.
///
/// Four signals count as a change: another app came to the front
/// (`NSWorkspace`), or the front app's focused window, main window or focused
/// window's title changed (Accessibility notifications). `ChangeCoalescer`
/// decides when a run of them becomes one `onChange`.
///
/// Without the Accessibility permission only app switches are reported, until
/// it is granted. Must
/// be started on the main thread; `onChange` is called there too.
public final class FocusChangeObserver {
    private var coalescer: ChangeCoalescer
    private let onChange: () -> Void
    private var activationObserver: NSObjectProtocol?
    private var pending: DispatchWorkItem?
    private var retry: DispatchWorkItem?

    /// The Accessibility observer for the front app, and what it watches.
    private var observer: AXObserver?
    private var observedApp: AXUIElement?
    private var observedWindow: AXUIElement?

    private static let appNotifications = [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]
    /// The first wait before subscribing again to an app that wasn't ready; it
    /// doubles up to `maxRetryDelay`, since asking a hung app blocks.
    private static let firstRetryDelay: TimeInterval = 0.25
    private static let maxRetryDelay: TimeInterval = 5
    /// Handed to Accessibility so the callback can find us; `stop()` runs
    /// before we go away, so the pointer never outlives `self`.
    private var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    public init(coalescer: ChangeCoalescer = ChangeCoalescer(), onChange: @escaping () -> Void) {
        self.coalescer = coalescer
        self.onChange = onChange
    }

    deinit { stop() }

    public func start() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self.watch(pid: app?.processIdentifier)
            self.changed(.focus)
        }
        watch(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    public func stop() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        pending?.cancel()
        pending = nil
        watch(pid: nil)
    }

    /// Schedules `onChange` for when the coalescer says to sample.
    private func changed(_ change: ChangeCoalescer.Change) {
        let now = ProcessInfo.processInfo.systemUptime
        let due = coalescer.changed(change, at: now)
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.coalescer.sampled(at: ProcessInfo.processInfo.systemUptime)
            self.onChange()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - now), execute: item)
    }

    /// Moves the Accessibility observer to the app with `pid`, or drops it.
    private func watch(pid: pid_t?) {
        retry?.cancel()
        retry = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observedApp = nil
        observedWindow = nil
        guard let pid else { return }

        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let created else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedApp = AXUIElementCreateApplication(pid)
        _ = subscribe(retryingAfter: Self.firstRetryDelay)
    }

    /// Subscribes to the front app's window changes. An app that is still
    /// launching or hung can't answer yet, and none does before Accessibility
    /// access is granted, so those are asked again for as long as the app
    /// stays in front.
    private func subscribe(retryingAfter delay: TimeInterval) -> Bool {
        guard let observer, let app = observedApp else { return false }
        for name in Self.appNotifications {
            let result = AXObserverAddNotification(observer, app, name as CFString, refcon)
            guard result == .cannotComplete || result == .apiDisabled else { continue }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retry = nil
                // Whatever changed before we were subscribed went unreported.
                if self.subscribe(retryingAfter: min(delay * 2, Self.maxRetryDelay)) { self.changed(.focus) }
            }
            retry = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return false
        }
        watchFocusedWindowTitle()
        return true
    }

    /// Title changes are posted by the window, not the app, so the observer
    /// follows the focused window as it changes.
    private func watchFocusedWindowTitle() {
        guard let observer, let app = observedApp else { return }
        if let window = observedWindow {
            _ = AXObserverRemoveNotification(observer, window, kAXTitleChangedNotification as CFString)
        }
        observedWindow = nil
        guard let window = MacActivitySampler.element(app, kAXFocusedWindowAttribute as String) else { return }
        if AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, refcon) == .success {
            observedWindow = window
        }
    }

    private static let callback: AXObserverCallback = { _, _, notification, refcon in
        guard let refcon else { return }
        let observer = Unmanaged<FocusChangeObserver>.fromOpaque(refcon).takeUnretainedValue()
        if (notification as String) == kAXTitleChangedNotification {
            observer.changed(.title)
        } else {
            observer.watchFocusedWindowTitle()
            observer.changed(.focus)
        }
    }
}
#endif
