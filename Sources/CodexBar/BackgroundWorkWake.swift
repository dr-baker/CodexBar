import Foundation

enum BackgroundWorkWake {
    enum CatchUpScope: String {
        case summary
        case spendDashboard
    }

    private struct ScheduledWake {
        let scheduler: NSBackgroundActivityScheduler
        let waiter: Task<Void, Error>

        func invalidate() {
            self.scheduler.invalidate()
            self.waiter.cancel()
        }
    }

    private static let minimumSystemScheduleDelay: Duration = .seconds(10 * 60)
    private static let maximumScheduleDeferral: Duration = .seconds(15 * 60)
    private static let maximumTolerance: Duration = .seconds(30)
    private static let toleranceDivisor = 10
    @MainActor private static var scheduledWakes: [CatchUpScope: ScheduledWake] = [:]

    static func tolerance(for delay: Duration) -> Duration {
        min(self.maximumTolerance, max(.zero, delay) / self.toleranceDivisor)
    }

    static func sleep(for delay: Duration) async throws {
        try await Task.sleep(for: delay, tolerance: self.tolerance(for: delay))
    }

    @MainActor
    static func waitForCatchUp(scope: CatchUpScope, minimumDelay: TimeInterval) async throws {
        try Task.checkCancellation()

        let delay = Duration.seconds(minimumDelay)
        guard delay >= self.minimumSystemScheduleDelay else {
            try await self.sleep(for: delay)
            return
        }

        let clock = ContinuousClock()
        let deadline = clock.now + delay
        let tolerance = self.tolerance(for: delay)
        let seconds = tolerance.components
        let scheduler =
            NSBackgroundActivityScheduler(identifier: "com.steipete.codexbar.cost-catch-up.\(scope.rawValue)")
        scheduler.tolerance = Double(seconds.seconds) + Double(seconds.attoseconds) / 1e18
        scheduler.interval = minimumDelay + scheduler.tolerance
        scheduler.repeats = false

        let (wake, signal) = AsyncStream<Void>.makeStream()
        let waiter = Task {
            try await self.waitForWake(
                wake, earliest: deadline, fallback: deadline + self.maximumScheduleDeferral, tolerance: tolerance)
        }
        self.scheduledWakes.removeValue(forKey: scope)?.invalidate()
        self.scheduledWakes[scope] = ScheduledWake(scheduler: scheduler, waiter: waiter)
        defer {
            if self.scheduledWakes[scope]?.scheduler === scheduler {
                self.scheduledWakes.removeValue(forKey: scope)?.invalidate()
            }
        }
        scheduler.schedule { completion in
            // Schedule the wake only. The catch-up loop rechecks power and scope before scanning.
            completion(.finished)
            signal.finish()
        }
        try await withTaskCancellationHandler {
            try await waiter.value
        } onCancel: {
            waiter.cancel()
        }
        try Task.checkCancellation()
        guard self.scheduledWakes[scope]?.scheduler === scheduler else { throw CancellationError() }
    }

    static func waitForWake(
        _ wake: AsyncStream<Void>,
        earliest: ContinuousClock.Instant,
        fallback: ContinuousClock.Instant,
        tolerance: Duration) async throws
    {
        let clock = ContinuousClock()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = wake.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
                if clock.now < earliest {
                    try await clock.sleep(until: earliest, tolerance: tolerance)
                }
            }
            group.addTask {
                try await clock.sleep(until: fallback, tolerance: tolerance)
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}
