import Foundation
import Testing
@testable import PortalCore

@Suite struct StepOutTests {
    @discardableResult
    func drain(_ step: inout StepOut, from start: TimeInterval, to end: TimeInterval) -> [StepOut.Action] {
        var actions: [StepOut.Action] = []
        for index in 0..<Int((end - start) / 0.05) {
            if let action = step.tick(start + Double(index) * 0.05) { actions.append(action) }
        }
        return actions
    }

    @Test func idleRelayStaysOutOfThePath() {
        var step = StepOut()
        step.edited(1)
        #expect(drain(&step, from: 0, to: 30).isEmpty)
        #expect(!step.armed)
    }

    @Test func stepsOutAfterTheEditedRequest() {
        var step = StepOut()
        let entered = step.searched(100)
        #expect(entered)
        let first = step.tick(100)
        #expect(first == .redirect)
        step.edited(103)
        #expect(Set(drain(&step, from: 100.05, to: 103 + step.timing.hold)) == [.redirect])
        #expect(step.armed)
        let after = drain(&step, from: 103 + step.timing.hold, to: 103 + step.timing.hold + 10)
        #expect(!step.armed)
        #expect(after == Array(repeating: .repair, count: step.timing.repairDelays.count))
        #expect(step.releasedBecause == .requestEdited)
    }

    @Test func stepsOutWhenNoSessionFollows() {
        var step = StepOut()
        let entered = step.searched(0)
        #expect(entered)
        drain(&step, from: 0, to: step.timing.searchLimit)
        #expect(step.armed)
        let action = step.tick(step.timing.searchLimit)
        #expect(action == .repair)
        #expect(!step.armed)
        #expect(step.releasedBecause == .noSessionStarted)
    }

    @Test func quickReconnectKeepsThePathForTheNewSession() {
        var step = StepOut()
        step.searched(0)
        step.edited(2)
        let reentered = step.searched(5)
        #expect(!reentered)
        drain(&step, from: 5, to: 2 + step.timing.hold + 5)
        #expect(step.armed)
    }

    @Test func unmatchedStreamStepsOutAtOnce() {
        var step = StepOut()
        step.searched(0)
        step.unmatched(3)
        let action = step.tick(3)
        #expect(action == .repair)
        #expect(!step.armed)
        #expect(step.releasedBecause == .streamStartedWithoutAMatchingRequest)
    }

    @Test func unmatchedDoesNotCutShortAnEditedSession() {
        var step = StepOut()
        step.searched(0)
        step.edited(1)
        step.unmatched(2)
        #expect(!drain(&step, from: 2, to: 1 + step.timing.hold - 0.1).contains(.repair))
        #expect(step.armed)
    }

    @Test func confirmationEndsTheHoldEarly() {
        var step = StepOut()
        step.searched(0)
        step.edited(1, hold: 15, reason: .ps5TargetNotReportedInTime)
        step.finish(3, reason: .ps5Confirmed)
        #expect(step.armed)
        #expect(drain(&step, from: 3, to: 4).contains(.repair))
        #expect(step.releasedBecause == .ps5Confirmed)
    }

    @Test func finishBeforeAnEditDoesNothing() {
        var step = StepOut()
        step.searched(0)
        step.finish(1, reason: .ps5Confirmed)
        drain(&step, from: 1, to: 5)
        #expect(step.armed)
    }

    @Test func newSearchCancelsPendingRepairs() {
        var step = StepOut()
        step.searched(0)
        step.edited(1)
        let action = step.tick(1 + step.timing.hold)
        #expect(action == .repair)
        let reentered = step.searched(1 + step.timing.hold + 0.05)
        #expect(reentered)
        #expect(!drain(&step, from: 1 + step.timing.hold + 0.05, to: 1 + step.timing.hold + 5).contains(.repair))
    }

    @Test func aPortalStuckSearchingLeavesAtTheSearchingLimitAndRests() {
        var step = StepOut()
        var now = 0.0
        while now <= step.timing.searchingLimit {
            step.searched(now)
            drain(&step, from: now, to: now + 10)
            now += 10
        }
        #expect(!step.armed)
        #expect(step.releasedBecause == .searchedTooLong)
        let afterRest = step.timing.searchingLimit + step.timing.restAfterSearching
        let duringRest = step.searched(afterRest - 1)
        #expect(!duringRest && !step.armed)
        let afterwards = step.searched(afterRest)
        #expect(afterwards && step.armed)
    }

    @Test func anEditedRequestRestartsTheSearchingClock() {
        var step = StepOut()
        step.searched(0)
        step.edited(250)
        step.searched(255)
        drain(&step, from: 255, to: 360)
        #expect(step.armed)
        drain(&step, from: 360, to: 380)
        #expect(!step.armed)
        #expect(step.releasedBecause == .noSessionStarted)
    }

    @Test func aRepeatedRequestRenewsTheHoldOnlyForAWhile() {
        var step = StepOut()
        step.searched(0)
        step.edited(2, hold: 15)
        step.edited(4, hold: 15)
        drain(&step, from: 4, to: 18.9)
        #expect(step.armed)
        var now = 10.0
        while now < 60 {
            step.edited(now, hold: 15)
            drain(&step, from: now, to: now + 5)
            now += 5
        }
        #expect(!step.armed)
        #expect(step.releasedBecause == .requestEdited)
    }

    @Test func aRepeatedRequestAfterConfirmationDoesNotKeepThePath() {
        var step = StepOut()
        step.searched(0)
        step.edited(1, hold: 15, reason: .ps5TargetNotReportedInTime)
        step.finish(3, reason: .ps5Confirmed)
        step.edited(3.2, hold: 15, reason: .ps5TargetNotReportedInTime)
        drain(&step, from: 3.2, to: 4)
        #expect(!step.armed)
        #expect(step.releasedBecause == .ps5Confirmed)
    }

    @Test func alternatingSearchesAndRequestsLeaveAtThePathLimitAndRest() {
        var step = StepOut()
        var now = 0.0, leftAt: TimeInterval?
        while now < 700, leftAt == nil {
            step.searched(now)
            step.edited(now, hold: 15)
            drain(&step, from: now, to: now + 5)
            if step.armed { now += 5 } else { leftAt = now }
        }
        let limit = step.timing.pathLimit
        #expect((leftAt ?? 0) >= limit)
        #expect((leftAt ?? .infinity) <= limit + 15 + step.timing.repeatedEditsFor)
        let duringRest = step.searched((leftAt ?? 0) + 5)
        #expect(!duringRest && !step.armed)
    }

    @Test func searchingAgainRightAfterEachReleaseStillRestsAtThePathLimit() {
        var step = StepOut()
        let limit = step.timing.pathLimit, rest = step.timing.restAfterSearching
        var now = 0.0, refusedAt: TimeInterval?
        while now < limit + 100, refusedAt == nil {
            if step.searched(now) {
                step.edited(now)
                _ = step.tick(now + step.timing.hold)
                #expect(!step.armed)
                now += step.timing.hold + 0.005
            } else {
                refusedAt = now
            }
        }
        let refused = refusedAt ?? .infinity
        #expect(refused >= limit && refused <= limit + step.timing.hold + 1)
        let duringRest = step.searched(refused + rest - 1)
        #expect(!duringRest && !step.armed)
        let afterRest = step.searched(refused + rest)
        #expect(afterRest && step.armed)
        step.edited(refused + rest)
        _ = step.tick(refused + rest + step.timing.hold)
        #expect(!step.armed)
        let soonAfter = step.searched(refused + rest + step.timing.hold + 0.005)
        #expect(soonAfter && step.armed)
    }

    @Test func startingOverKeepsTheSearchingClock() {
        var step = StepOut()
        var now = 0.0
        while now <= step.timing.searchingLimit {
            step.startOver()
            let entered = step.searched(now)
            #expect(entered)
            drain(&step, from: now, to: now + 10)
            now += 10
        }
        #expect(!step.armed)
        #expect(step.releasedBecause == .searchedTooLong)
    }

    @Test func aSessionsDelaysAreExactUpToTheLimitAndSampledBeyondIt() throws {
        var few = RelayStatus.DelaySamples()
        #expect(few.summary == nil)
        let short = (0..<1000).map { Double(($0 * 37) % 1000) / 1000 }
        short.forEach { few.add($0) }
        #expect(few.summary == RelayStatus.DelaySummary(samples: short))
        var many = RelayStatus.DelaySamples()
        for index in 0..<100_000 { many.add(index == 77_777 ? 5 : Double(index) / 1_000_000) }
        #expect(many.kept.count <= RelayStatus.DelaySamples.limit)
        let summary = try #require(many.summary)
        #expect(summary.samples == 100_000)
        #expect(summary.maxMs == 5000)
        #expect(abs(summary.medianMs - 50) < 1)
        #expect(abs(summary.p95Ms - 95) < 1)
    }

    @Test func targetsKeepTheirRangeAndTheLatestReports() {
        var targets = RelayStatus.Targets(afterEdit: 0, mbps: 60)
        for index in 1..<1000 { targets.add(afterEdit: Double(index), mbps: index == 5 ? 20 : index == 6 ? 99 : 65) }
        #expect(targets.reports == 1000)
        #expect(targets.minMbps == 20 && targets.maxMbps == 99 && targets.lastMbps == 65)
        #expect(targets.recent.count == RelayStatus.Targets.recentLimit)
        #expect(targets.recent.last == [999, 65])
    }

    @Test func redirectsRepeatAtTheConfiguredInterval() {
        var step = StepOut()
        step.searched(0)
        var times: [TimeInterval] = []
        var now = 0.0
        while now < 1.0 {
            if step.tick(now) == .redirect { times.append(now) }
            now += 0.001
        }
        #expect(times.count == 10)
        #expect(times.first == 0)
        #expect(abs((times.last ?? 0) - 0.9) < 0.002)
    }

    @Test func delaySummary() {
        #expect(RelayStatus.DelaySummary.summary([]) == nil)
        let summary = RelayStatus.DelaySummary(samples: Array(repeating: 0.001, count: 19) + [0.010])
        #expect(summary.medianMs == 1.0)
        #expect(summary.maxMs == 10.0)
        #expect(summary.samples == 20)
        #expect(summary.p95Ms == 1.0)
    }
}
