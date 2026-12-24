import Foundation

public struct StepOut: Sendable {
    public enum Action: Equatable, Sendable {
        case redirect
        case repair
    }

    public enum Reason: String, Equatable, Sendable, Codable {
        case requestEdited = "request edited"
        case noSessionStarted = "no session started"
        case streamStartedWithoutAMatchingRequest = "stream started without a matching request"
        case ps5TargetNotReportedInTime = "PS5 target not reported in time"
        case ps5Confirmed = "PS5 confirmed"
        case ps5DidNotAcceptTheBoost = "PS5 did not accept the boost"
        case searchedTooLong = "Portal kept searching without a session"
    }

    public struct Timing: Sendable {
        public var searchLimit: TimeInterval = 120
        public var searchingLimit: TimeInterval = 300
        public var restAfterSearching: TimeInterval = 15
        public var hold: TimeInterval = 8
        public var redirectEvery: TimeInterval = 0.1
        public var repairDelays: [TimeInterval] = [0, 0.1, 0.3, 1, 3]

        public init() {}
    }

    public var timing: Timing
    public private(set) var armed = false
    public var twoWay = false
    public private(set) var releasedBecause: Reason?

    private var releaseAt: TimeInterval?
    private var deadline: TimeInterval = 0
    private var nextRedirect: TimeInterval = 0
    private var repairs: [TimeInterval] = []
    private var reason: Reason?
    private var searchingSince: TimeInterval?
    private var restUntil: TimeInterval = -.infinity

    public init(timing: Timing = Timing()) {
        self.timing = timing
    }

    @discardableResult
    public mutating func searched(_ now: TimeInterval) -> Bool {
        guard now >= restUntil else { return false }
        let entered = !armed
        if entered {
            armed = true
            nextRedirect = now
            repairs = []
            searchingSince = nil
        }
        releaseAt = nil
        reason = nil
        let since = searchingSince ?? now
        searchingSince = since
        if now + timing.searchLimit <= since + timing.searchingLimit {
            deadline = now + timing.searchLimit
        } else {
            deadline = since + timing.searchingLimit
            reason = .searchedTooLong
        }
        return entered
    }

    public mutating func edited(_ now: TimeInterval, hold: TimeInterval? = nil, reason: Reason = .requestEdited) {
        guard armed else { return }
        releaseAt = now + (hold ?? timing.hold)
        self.reason = reason
        searchingSince = nil
    }

    public mutating func finish(_ now: TimeInterval, reason: Reason) {
        guard armed, releaseAt != nil else { return }
        releaseAt = min(releaseAt ?? now, now + 0.5)
        self.reason = reason
    }

    public mutating func unmatched(_ now: TimeInterval) {
        guard armed, releaseAt == nil else { return }
        releaseAt = now
        reason = .streamStartedWithoutAMatchingRequest
    }

    public var nextActionAt: TimeInterval? {
        if armed {
            let leaving = releaseAt ?? deadline
            return min(leaving, nextRedirect)
        }
        return repairs.first
    }

    public mutating func tick(_ now: TimeInterval) -> Action? {
        if armed {
            let limit = releaseAt ?? deadline
            if now >= limit {
                releasedBecause = reason ?? .noSessionStarted
                if releasedBecause == .searchedTooLong { restUntil = now + timing.restAfterSearching }
                searchingSince = nil
                armed = false
                releaseAt = nil
                reason = nil
                repairs = timing.repairDelays.map { now + $0 }
            } else if now >= nextRedirect {
                nextRedirect = now + timing.redirectEvery
                return .redirect
            }
        }
        if let first = repairs.first, now >= first {
            repairs.removeFirst()
            return .repair
        }
        return nil
    }
}
