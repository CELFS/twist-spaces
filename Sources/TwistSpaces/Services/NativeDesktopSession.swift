import AppKit
import OSLog

struct DesktopTransition {
    let destinationID: UInt64
    private let settleTime: Duration
    private var stable: (revision: Int, since: ContinuousClock.Instant)?

    init(destinationID: UInt64, afterMissionControl: Bool) {
        self.destinationID = destinationID
        // The temporary desktop can outlive the Mission Control AX group during the exit animation.
        settleTime = afterMissionControl ? .milliseconds(500) : .milliseconds(200)
    }

    mutating func ready(current: ManagedDisplaySpaces.Space?, revision: Int,
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard current?.kind == .desktop, current?.id == destinationID else {
            stable = nil
            return false
        }
        guard let stable, stable.revision == revision else {
            stable = (revision, now)
            return false
        }
        return stable.since.duration(to: now) >= settleTime
    }
}

@MainActor
final class NativeDesktopSession {
    let target: NativeDisplayTarget
    private var destinationID: UInt64?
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

    func prepare(beforeSwitch: (() -> Void)? = nil) async throws {
        try Task.checkCancellation()
        let layout = try ManagedDisplaySpaces.read(on: target)
        destinationID = layout.destinationID
        #if DEBUG
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Prepare desktop display=\(self.target.displayID) current=\(layout.current.id) destination=\(layout.destinationID) switching=\(layout.requiresSwitch)")
        #endif
        if layout.requiresSwitch {
            beforeSwitch?()
            try await NewWindowService.shared.selectFirstDesktop(on: target, layout: layout)
        }
        try await verifyDesktop(afterMissionControl: layout.requiresSwitch)
    }

    var isActive: Bool {
        guard let destinationID, verifiedRevision == spaceRevision,
              let layout = try? ManagedDisplaySpaces.read(on: target) else { return false }
        return layout.current.kind == .desktop && layout.current.id == destinationID
    }

    func ensureActive() async throws {
        try Task.checkCancellation()
        if isActive { return }
        // An application can change Spaces during launch. Revalidate without sending another command.
        try await verifyDesktop()
    }

    private func verifyDesktop(afterMissionControl: Bool = false) async throws {
        guard let destinationID else { throw NativeSplitError.windowPlacementUnavailable }
        let observation = WindowObservation(timeout: .seconds(5))
        var transition = DesktopTransition(destinationID: destinationID, afterMissionControl: afterMissionControl)
        var current: ManagedDisplaySpaces.Space?
        verifiedRevision = nil
        repeat {
            try Task.checkCancellation()
            do { current = try ManagedDisplaySpaces.read(on: target).current }
            catch NativeSplitError.windowPlacementUnavailable { current = nil }
            // Notifications can arrive late or refer to a different display. Only the Space ID proves arrival.
            guard transition.ready(current: current, revision: spaceRevision) else { continue }
            verifiedRevision = spaceRevision
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Desktop ready display=\(self.target.displayID) destination=\(destinationID) changes=\(self.spaceRevision)")
            #endif
            return
        } while try await observation.wait(forEvents: true)
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Desktop unavailable display=\(self.target.displayID) current=\(current?.id ?? 0) destination=\(destinationID) changes=\(self.spaceRevision)")
        throw NativeSplitError.windowPlacementUnavailable
    }

    func close() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        destinationID = nil
        verifiedRevision = nil
    }
}
