import Foundation

enum WindowStabilityPolicy {
    static let defaultMinimumAge: TimeInterval = 2.5
    static let minimumAgeRange: ClosedRange<TimeInterval> = 0.5...8
    static let minimumAgeStep: TimeInterval = 0.5

    enum VisibilityAction { case ready, focus, observe }

    static func visibilityAction(visible: Bool, origin: NativeWindowOrigin, requireWindowed: Bool,
                                 requestedFocus: Bool) -> VisibilityAction {
        if visible { return .ready }
        if origin == .created, requireWindowed, !requestedFocus { return .focus }
        return .observe
    }

    static func clampedMinimumAge(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return defaultMinimumAge }
        return min(max(value, minimumAgeRange.lowerBound), minimumAgeRange.upperBound)
    }
}

// Only observations may repeat. Commands and pointer events stay outside the polling loop.
struct WindowObservation {
    private let deadline: ContinuousClock.Instant
    private let interval: Duration

    init(timeout: Duration, interval: Duration = .milliseconds(100)) {
        deadline = .now + timeout
        self.interval = interval
    }

    func wait(forEvents: Bool = false) async throws -> Bool {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { return false }
        let next = min(ContinuousClock.now + interval, deadline)
        if forEvents {
            try await WindowEvents.shared.wait(until: next)
        } else {
            try await Task.sleep(until: next, clock: .continuous)
        }
        return ContinuousClock.now < deadline
    }
}

// Count elapsed time, not the number of notifications delivered during one animation frame.
struct StableWindowFrames {
    private var frames: [CGRect] = []
    private var since: ContinuousClock.Instant?

    mutating func observe(_ sample: [CGRect], for duration: Duration, now: ContinuousClock.Instant = .now) -> Bool {
        guard !sample.isEmpty else {
            frames = []
            since = nil
            return false
        }
        guard let since, frames.count == sample.count,
              zip(frames, sample).allSatisfy({ NativeSplitGeometry.approximatelyEqual($0, $1) }) else {
            frames = sample
            self.since = now
            return false
        }
        return since.duration(to: now) >= duration
    }
}
