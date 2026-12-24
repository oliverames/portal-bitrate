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
        // How long repeats of the edited request may keep renewing the hold that the first one began.
        public var repeatedEditsFor: TimeInterval = 15
        // The longest time from the first entry, however often the relay steps out and back in, until it has stayed out
        // for `restAfterSearching`.
        public var pathLimit: TimeInterval = 600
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
    private var enteredAt: TimeInterval?
    private var leftAt: TimeInterval?
    private var firstEditAt: TimeInterval?
    private var finishing = false

    public init(timing: Timing = Timing()) {
        self.timing = timing
    }

    @discardableResult
    public mutating func searched(_ now: TimeInterval) -> Bool {
        guard now >= restUntil else { return false }
        if !armed, let leftAt {
            if now >= leftAt + timing.restAfterSearching {
                enteredAt = nil
            } else if let enteredAt, now >= enteredAt + timing.pathLimit {
                return false
            }
        }
        let entered = !armed
        if entered {
            armed = true
            leftAt = nil
            nextRedirect = now
            repairs = []
        }
        releaseAt = nil
        reason = nil
        firstEditAt = nil
        finishing = false
        let since = searchingSince ?? now
        searchingSince = since
        let entry = enteredAt ?? now
        enteredAt = entry
        let limit = min(since + timing.searchingLimit, entry + timing.pathLimit)
        if now + timing.searchLimit <= limit {
            deadline = now + timing.searchLimit
        } else {
            deadline = limit
            reason = .searchedTooLong
        }
        return entered
    }

    public mutating func edited(_ now: TimeInterval, hold: TimeInterval? = nil, reason: Reason = .requestEdited) {
        guard armed, !finishing else { return }
        let hold = hold ?? timing.hold
        let first = firstEditAt ?? now
        firstEditAt = first
        let last = min(first, (enteredAt ?? now) + timing.pathLimit) + hold + timing.repeatedEditsFor
        releaseAt = min(now + hold, last)
        self.reason = reason
        searchingSince = nil
    }

    public mutating func finish(_ now: TimeInterval, reason: Reason) {
        guard armed, releaseAt != nil else { return }
        finishing = true
        releaseAt = min(releaseAt ?? now, now + 0.5)
        self.reason = reason
    }

    public mutating func unmatched(_ now: TimeInterval) {
        guard armed, releaseAt == nil else { return }
        releaseAt = now
        reason = .streamStartedWithoutAMatchingRequest
    }

    /// Leaves without repairs so that the next search enters again; the limits keep counting from the first entry.
    public mutating func startOver() {
        armed = false
        twoWay = false
        releaseAt = nil
        reason = nil
        repairs = []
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
                leftAt = now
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
