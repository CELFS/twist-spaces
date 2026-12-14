import AppKit
import ApplicationServices
import OSLog

struct DesktopTransition {
    let switchingFrom: Int?
    private var stable: (revision: Int, since: ContinuousClock.Instant)?

    init(switchingFrom: Int?) {
        self.switchingFrom = switchingFrom
    }

    mutating func ready(revision: Int, originalVisible: Bool, fullscreen: Bool,
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard switchingFrom != revision, !originalVisible, !fullscreen else {
            stable = nil
            return false
        }
        guard let stable, stable.revision == revision else {
            stable = (revision, now)
            return false
        }
        return stable.since.duration(to: now) >= .milliseconds(200)
    }
}

@MainActor
final class NativeDesktopSession {
    let target: NativeDisplayTarget
    private var originalFullscreen = Set<CGWindowID>()
    private var spaceObserver: NSObjectProtocol?
    private var spaceRevision = 0
    private var verifiedRevision: Int?

    init(target: NativeDisplayTarget) {
        self.target = target
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceRevision += 1 }
            Task { await WindowEvents.shared.changed() }
        }
    }

    // System presentation reflects the foreground app, not every attached display.
    private var fullscreenOwner: pid_t? {
        guard NSApplication.shared.currentSystemPresentationOptions.contains(.fullScreen),
              NSScreen.screens.count == 1 || NativeDisplayTarget(screen: NSScreen.main)?.displayID == target.displayID
        else { return nil }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func prepare() async throws {
        guard let bounds = target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
        let revision = spaceRevision
        let owner = fullscreenOwner
        originalFullscreen = try await NewWindowService.shared.visibleFullscreenIDs(on: bounds, fullscreenOwner: owner)
        try Task.checkCancellation()
        guard revision == spaceRevision else { throw NativeSplitError.windowPlacementUnavailable }
        // A display can have several ordinary desktops. Keep the one the user is working on.
        let switchRequired = owner != nil || !originalFullscreen.isEmpty
        #if DEBUG
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Prepare desktop display=\(self.target.displayID) original=\(self.originalFullscreen.count) systemFullscreen=\(owner != nil) switching=\(switchRequired)")
        #endif
        if switchRequired {
            try await NewWindowService.shared.selectFirstDesktop(on: target)
        }
        try await verifyDesktop(switchingFrom: switchRequired ? revision : nil)
    }

    var isActive: Bool {
        verifiedRevision == spaceRevision && fullscreenOwner == nil && target.activeBounds() != nil
    }

    func ensureActive() async throws {
        try Task.checkCancellation()
        if isActive {
            let originalVisible = await NewWindowService.shared.anyVisible(originalFullscreen)
            if !originalVisible && isActive { return }
        }
        // An application can change Spaces during launch. Revalidate without sending another command.
        try await verifyDesktop(switchingFrom: nil)
    }

    private func verifyDesktop(switchingFrom: Int?) async throws {
        let service = NewWindowService.shared
        let observation = WindowObservation(timeout: .seconds(5))
        var transition = DesktopTransition(switchingFrom: switchingFrom)
        var oldSpaceVisible = false
        var fullscreen = false
        verifiedRevision = nil
        repeat {
            try Task.checkCancellation()
            guard let bounds = target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
            let revision = spaceRevision
            oldSpaceVisible = await service.anyVisible(originalFullscreen)
            fullscreen = fullscreenOwner != nil
            if !oldSpaceVisible, !fullscreen, revision != switchingFrom {
                fullscreen = try await !service.visibleFullscreenIDs(on: bounds).isEmpty
            }
            try Task.checkCancellation()
            fullscreen = fullscreen || fullscreenOwner != nil
            guard revision == spaceRevision,
                  transition.ready(revision: revision, originalVisible: oldSpaceVisible, fullscreen: fullscreen)
            else { continue }
            verifiedRevision = revision
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Desktop ready display=\(self.target.displayID) fullscreen=\(self.originalFullscreen.count) changes=\(revision)")
            #endif
            return
        } while try await observation.wait(forEvents: true)
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Desktop unavailable display=\(self.target.displayID) fullscreen=\(fullscreen) changes=\(self.spaceRevision) originalVisible=\(oldSpaceVisible)")
        throw NativeSplitError.windowPlacementUnavailable
    }

    func close() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        verifiedRevision = nil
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

    func visibleFullscreenIDs(on display: CGRect, fullscreenOwner: pid_t? = nil) throws -> Set<CGWindowID> {
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { throw NewWindowError.readFailed }
        var result = Set<CGWindowID>()
        let owners = Set(entries.compactMap { entry -> pid_t? in
            guard (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != getpid(),
                  let frame = bounds(of: entry), NativeSplitGeometry.isOnDisplay(frame, display: display),
                  NativeSplitGeometry.coversFullscreenHeight(frame, display: display) else { return nil }
            if pid == fullscreenOwner, let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                result.insert(id)
            }
            return pid
        })
        for pid in owners {
            try Task.checkCancellation()
            let app = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(app, 0.2)
            var windows = NativeAX.value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            // The focused browser window can be available before it appears in AXWindows.
            if let focused = NativeAX.element(app, kAXFocusedWindowAttribute),
               !windows.contains(where: { CFEqual($0, focused) }) { windows.append(focused) }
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
