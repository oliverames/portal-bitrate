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
