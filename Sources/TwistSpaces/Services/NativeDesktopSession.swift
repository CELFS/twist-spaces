import AppKit
import ApplicationServices
import OSLog

struct DesktopTransition {
    enum Action: Equatable { case activate, selectWindow, wait, ready }

    private var activationRequested = false
    private var windowSelected = false
    private var stable: (revision: Int, since: ContinuousClock.Instant)?

    mutating func next(appActive: Bool, onTargetDesktop: Bool, originalVisible: Bool,
                       revision: Int, now: ContinuousClock.Instant = .now) -> Action {
        if onTargetDesktop && !originalVisible {
            if let stable, stable.revision == revision {
                return stable.since.duration(to: now) >= .milliseconds(100) ? .ready : .wait
            }
            stable = (revision, now)
            return .wait
        }
        stable = nil
        if !appActive && !activationRequested {
            activationRequested = true
            return .activate
        }
        if appActive && !windowSelected {
            windowSelected = true
            return .selectWindow
        }
        return .wait
    }
}

// Unlike the floating HUD, this ordinary window belongs to one desktop on the requested display.
// Activating it lets macOS select a desktop without changing either member of an existing split.
@MainActor
final class NativeDesktopSession {
    private final class DesktopWindow: NSWindow {
        var selecting = false
        override var canBecomeKey: Bool { selecting }
        override var canBecomeMain: Bool { selecting }

        init(screen: NSScreen) {
            let frame = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 2, height: 2)
            super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            collectionBehavior = [.primary, .managed, .fullScreenNone, .ignoresCycle]
            animationBehavior = .none
            isReleasedWhenClosed = false
            isExcludedFromWindowsMenu = true
            isRestorable = false
            ignoresMouseEvents = true
            isOpaque = false
            hasShadow = false
            backgroundColor = .clear
            orderBack(nil)
        }

        func select() {
            selecting = true
            makeKeyAndOrderFront(nil)
            makeMain()
        }

        func park() {
            if isKeyWindow { resignKey() }
            if isMainWindow { resignMain() }
            selecting = false
            orderBack(nil)
        }
    }

    // Establish a real Space association while the control window is on the desktop.
    // Creating a window only after entering Split View leaves its destination up to AppKit.
    private static var desktops: [CGDirectDisplayID: DesktopWindow] = [:]

    static func syncDisplays() {
        let screens = NSScreen.screens
        let ids = Set(screens.compactMap { NativeDisplayTarget(screen: $0)?.displayID })
        for id in Set(desktops.keys).subtracting(ids) {
            desktops.removeValue(forKey: id)?.close()
        }
        for screen in screens {
            guard let id = NativeDisplayTarget(screen: screen)?.displayID else { continue }
            if let existing = desktops[id], screen.frame.contains(existing.frame) { continue }
            desktops[id]?.close()
            desktops[id] = DesktopWindow(screen: screen)
        }
    }

    static func closeDisplays() {
        for window in desktops.values { window.close() }
        desktops.removeAll()
    }

    let target: NativeDisplayTarget
    private var anchor: DesktopWindow
    private var originalFullscreen = Set<CGWindowID>()
    private var spaceObserver: NSObjectProtocol?
    private var spaceRevision = 0

    init(target: NativeDisplayTarget) throws {
        if Self.desktops[target.displayID] == nil { Self.syncDisplays() }
        guard let window = Self.desktops[target.displayID] else { throw NativeSplitError.targetDisplayUnavailable }
        self.target = target
        anchor = window
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceRevision += 1 }
            Task { await WindowEvents.shared.changed() }
        }
    }

    func prepare() async throws {
        guard let bounds = target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
        originalFullscreen = await NewWindowService.shared.visibleFullscreenIDs(on: bounds)
        try Task.checkCancellation()
        // A display can have several ordinary desktops. Keep the one the user is working on.
        if originalFullscreen.isEmpty, !isActive, let screen = anchor.screen,
           NativeDisplayTarget(screen: screen)?.displayID == target.displayID {
            let local = DesktopWindow(screen: screen)
            if local.isOnActiveSpace && local.isVisible {
                anchor.close()
                anchor = local
                Self.desktops[target.displayID] = local
            } else {
                local.close()
            }
        }
        try await ensureActive()
    }

    var isActive: Bool {
        anchor.isVisible && anchor.isOnActiveSpace && NativeDisplayTarget(screen: anchor.screen)?.displayID == target.displayID
    }

    func ensureActive() async throws {
        try Task.checkCancellation()
        guard target.activeBounds() != nil else { throw NativeSplitError.targetDisplayUnavailable }
        let service = NewWindowService.shared
        let observation = WindowObservation(timeout: .seconds(5))
        var transition = DesktopTransition()
        var oldSpaceVisible = false
        let app = NSApplication.shared
        repeat {
            guard target.activeBounds() != nil, Self.desktops[target.displayID] === anchor else {
                throw NativeSplitError.targetDisplayUnavailable
            }
            let revision = spaceRevision
            oldSpaceVisible = await service.anyVisible(originalFullscreen)
            try Task.checkCancellation()
            guard revision == spaceRevision else { continue }
            let action = transition.next(appActive: app.isActive, onTargetDesktop: isActive,
                                         originalVisible: oldSpaceVisible, revision: revision)
            switch action {
            case .activate:
                anchor.selecting = true
                app.activate()
            case .selectWindow:
                anchor.select()
            case .ready:
                #if DEBUG
                if anchor.selecting {
                    Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Desktop ready display=\(self.target.displayID) fullscreen=\(self.originalFullscreen.count) changes=\(revision)")
                }
                #endif
                return
            case .wait:
                break
            }
        } while try await observation.wait(forEvents: true)
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Desktop unavailable display=\(self.target.displayID) fullscreen=\(self.originalFullscreen.count) changes=\(self.spaceRevision) active=\(app.isActive) onDesktop=\(self.isActive) originalVisible=\(oldSpaceVisible) key=\(self.anchor.isKeyWindow)")
        throw NativeSplitError.windowPlacementUnavailable
    }

    func close() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        if anchor.selecting, Self.desktops[target.displayID] === anchor { anchor.park() }
    }
}

extension NewWindowService {
    func anyVisible(_ ids: Set<CGWindowID>) -> Bool {
        guard !ids.isEmpty else { return false }
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return true }
        return entries.contains { entry in
            guard let number = entry[kCGWindowNumber as String] as? NSNumber else { return false }
            return ids.contains(number.uint32Value)
        }
    }

    func visibleFullscreenIDs(on display: CGRect) -> Set<CGWindowID> {
        let entries = windowEntries(onScreen: true)
        let owners = Set(entries.compactMap { entry -> pid_t? in
            guard (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != getpid(),
                  let frame = bounds(of: entry), NativeSplitGeometry.isOnDisplay(frame, display: display),
                  NativeSplitGeometry.coversFullscreenHeight(frame, display: display) else { return nil }
            return pid
        })
        var result = Set<CGWindowID>()
        for pid in owners {
            let app = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(app, 0.2)
            guard let windows = NativeAX.value(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for window in windows {
                _ = AXUIElementSetMessagingTimeout(window, 0.2)
                guard NativeAX.fullscreen(window) == true, let frame = NativeAX.frame(window),
                      NativeSplitGeometry.isOnDisplay(frame, display: display) else { continue }
                let number = NativeAX.value(window, "AXWindowNumber") as? NSNumber
                if let id = try? NativeWindowIdentity.resolve(number: number?.uint32Value, in: entries, pid: pid, frame: frame) {
                    result.insert(id)
                }
            }
        }
        return result
    }
}
