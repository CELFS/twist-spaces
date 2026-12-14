import Foundation

enum WindowStabilityPolicy {
    static let defaultMinimumAge: TimeInterval = 2.5
    static let minimumAgeRange: ClosedRange<TimeInterval> = 0.5...8
    static let minimumAgeStep: TimeInterval = 0.5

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

    func wait() async throws -> Bool {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(until: min(.now + interval, deadline), clock: .continuous)
        return ContinuousClock.now < deadline
    }
}
