import AppKit
import ApplicationServices
import OSLog

// Notifications only wake a reader. A fresh AX/WindowServer snapshot decides whether it can advance.
actor WindowEvents {
    static let shared = WindowEvents()
    private var sleepers: [Int: Task<Void, Never>] = [:]
    private var nextID = 0

    func changed() {
        for sleeper in sleepers.values { sleeper.cancel() }
    }

    func wait(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        let sleeper = Task<Void, Never> {
            try? await Task.sleep(until: deadline, clock: .continuous)
        }
        sleepers[id] = sleeper
        defer { sleepers[id] = nil }
        await withTaskCancellationHandler {
            await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
        try Task.checkCancellation()
    }
}

// Scoped to one acquisition or pairing operation. No callback retains an AX window or an owner.
final class WindowEventSource {
    private var observers: [AXObserver] = []

    init(pids: Set<pid_t>) {
        for pid in pids {
            var observer: AXObserver?
            let status = AXObserverCreate(pid, { _, _, _, _ in
                Task { await WindowEvents.shared.changed() }
            }, &observer)
            guard status == .success, let observer else { continue }
            let app = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(app, 0.5)
            let names = [kAXApplicationActivatedNotification, kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                         kAXWindowMovedNotification, kAXWindowResizedNotification, kAXUIElementDestroyedNotification]
            var registered = 0
            for name in names {
                if AXObserverAddNotification(observer, app, name as CFString, nil) == .success { registered += 1 }
            }
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("AX observer pid=\(pid) notifications=\(registered)")
            #endif
            guard registered > 0 else { continue }
            observers.append(observer)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    func stop() {
        for observer in observers {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observers.removeAll()
    }
}
