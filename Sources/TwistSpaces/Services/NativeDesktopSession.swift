import AppKit
import ApplicationServices
import OSLog

// Unlike the floating HUD, this ordinary window belongs to one desktop on the requested display.
// Activating it lets macOS select a desktop without changing either member of an existing split.
@MainActor
final class NativeDesktopSession {
    private final class DesktopWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    let target: NativeDisplayTarget
    private let anchor: DesktopWindow
    private var originalFullscreen = Set<CGWindowID>()
    private var spaceObserver: NSObjectProtocol?
    private var spaceRevision = 0

    init(target: NativeDisplayTarget) throws {
        guard let screen = NSScreen.screens.first(where: { NativeDisplayTarget(screen: $0)?.displayID == target.displayID })
        else { throw NativeSplitError.targetDisplayUnavailable }
        self.target = target
        let frame = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 2, height: 2)
        anchor = DesktopWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        anchor.collectionBehavior = [.primary, .fullScreenNone, .ignoresCycle]
        anchor.animationBehavior = .none
        anchor.isReleasedWhenClosed = false
        anchor.ignoresMouseEvents = true
        anchor.isOpaque = false
        anchor.hasShadow = false
        anchor.backgroundColor = .clear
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
        anchor.orderFront(nil)
        try await ensureActive()
    }

    var isActive: Bool {
        anchor.isVisible && anchor.isOnActiveSpace && NativeDisplayTarget(screen: anchor.screen)?.displayID == target.displayID
    }

    func ensureActive() async throws {
        try Task.checkCancellation()
        guard target.activeBounds() != nil else { throw NativeSplitError.targetDisplayUnavailable }
        let service = NewWindowService.shared
        let needsSwitch = await service.anyVisible(originalFullscreen) || !isActive
        if needsSwitch {
            anchor.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
        }
        let observation = WindowObservation(timeout: .seconds(5))
        var stable: (revision: Int, since: ContinuousClock.Instant)?
        repeat {
            guard target.activeBounds() != nil else { throw NativeSplitError.targetDisplayUnavailable }
            let revision = spaceRevision
            let oldSpaceVisible = await service.anyVisible(originalFullscreen)
            if isActive, !oldSpaceVisible, revision == spaceRevision {
                if let stable, stable.revision == revision {
                    if stable.since.duration(to: .now) >= .milliseconds(100) {
                        #if DEBUG
                        if needsSwitch {
                            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Desktop ready display=\(self.target.displayID) fullscreen=\(self.originalFullscreen.count) changes=\(revision)")
                        }
                        #endif
                        return
                    }
                } else {
                    stable = (revision, .now)
                }
            } else {
                stable = nil
            }
        } while try await observation.wait(forEvents: true)
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Desktop unavailable display=\(self.target.displayID) fullscreen=\(self.originalFullscreen.count) changes=\(self.spaceRevision)")
        throw NativeSplitError.windowPlacementUnavailable
    }

    func close() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        anchor.orderOut(nil)
        anchor.close()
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
