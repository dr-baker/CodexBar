import Foundation
import Testing
@testable import CodexBar

struct BackgroundWorkPowerPolicyTests {
    @Test
    func `disabled mode preserves requested automatic intervals`() {
        #expect(BackgroundWorkPowerPolicy.automaticInterval(nil, lowPowerModeEnabled: false) == nil)
        #expect(BackgroundWorkPowerPolicy.automaticInterval(300, lowPowerModeEnabled: false) == 300)
        #expect(BackgroundWorkPowerPolicy.automaticInterval(3600, lowPowerModeEnabled: false) == 3600)
    }

    @Test
    func `enabled mode clamps automatic intervals to thirty minutes`() {
        #expect(BackgroundWorkPowerPolicy.automaticInterval(nil, lowPowerModeEnabled: true) == nil)
        #expect(BackgroundWorkPowerPolicy.automaticInterval(60, lowPowerModeEnabled: true) == 1800)
        #expect(BackgroundWorkPowerPolicy.automaticInterval(1800, lowPowerModeEnabled: true) == 1800)
        #expect(BackgroundWorkPowerPolicy.automaticInterval(3600, lowPowerModeEnabled: true) == 3600)
    }

    @Test
    func `background refresh tolerance scales with the delay and has a thirty second cap`() {
        #expect(BackgroundWorkWake.tolerance(for: .zero) == .zero)
        #expect(BackgroundWorkWake.tolerance(for: .seconds(60)) == .seconds(6))
        #expect(BackgroundWorkWake.tolerance(for: .seconds(300)) == .seconds(30))
        #expect(BackgroundWorkWake.tolerance(for: .seconds(1800)) == .seconds(30))
    }

    @Test
    func `early system wake waits for the minimum delay`() async throws {
        let (wake, signal) = AsyncStream<Void>.makeStream()
        signal.finish()
        let earliest = ContinuousClock.now + .milliseconds(20)

        try await BackgroundWorkWake.waitForWake(
            wake, earliest: earliest, fallback: earliest + .seconds(1), tolerance: .zero)

        #expect(ContinuousClock.now >= earliest)
    }

    @Test
    func `an absent system wake falls back to the deadline`() async throws {
        let (wake, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let earliest = ContinuousClock.now
        let fallback = earliest + .milliseconds(20)

        try await BackgroundWorkWake.waitForWake(
            wake, earliest: earliest, fallback: fallback, tolerance: .zero)

        #expect(ContinuousClock.now >= fallback)
    }

    @Test
    func `usage refresh wiring applies the shared policy`() {
        #expect(UsageStore.effectiveAutomaticRefreshInterval(
            60,
            lowPowerModeEnabled: false) == 60)
        #expect(UsageStore.effectiveAutomaticRefreshInterval(
            60,
            lowPowerModeEnabled: true) == 1800.0)
        #expect(UsageStore.effectiveAutomaticRefreshInterval(
            nil,
            lowPowerModeEnabled: true) == nil)
    }
}
