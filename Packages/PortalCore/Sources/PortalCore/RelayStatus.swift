import Foundation

public struct RelayStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case running
        case disabled
        case waiting
        case error
        case stopped
    }

    public struct Counts: Codable, Equatable, Sendable {
        public var searches = 0
        public var editedRequests = 0
        public var unmatchedSessions = 0
        public var forwarded = 0
        public var forwardedFromPS5 = 0
        public init() {}
    }

    public struct DelaySummary: Codable, Equatable, Sendable {
        public var samples: Int
        public var medianMs: Double
        public var p95Ms: Double
        public var maxMs: Double

        public init(samples: [TimeInterval]) {
            let ordered = samples.sorted()
            self.samples = ordered.count
            let middle = ordered.count / 2
            let median = ordered.count % 2 == 1 ? ordered[middle] : (ordered[middle - 1] + ordered[middle]) / 2
            let p95 = ordered[ordered.count > 1 ? Int(Double(ordered.count) * 0.95) - 1 : 0]
            medianMs = Self.millis(median)
            p95Ms = Self.millis(p95)
            maxMs = Self.millis(ordered.last ?? 0)
        }

        public static func summary(_ samples: [TimeInterval]) -> DelaySummary? {
            samples.isEmpty ? nil : DelaySummary(samples: samples)
        }

        fileprivate static func millis(_ seconds: TimeInterval) -> Double {
            (seconds * 1000).rounded(toPlaces: 3)
        }
    }

    /// Delays of a whole session in bounded memory: every one up to `limit`, then an even spread of them.
    public struct DelaySamples: Sendable {
        public static let limit = 4096
        public private(set) var count = 0
        private(set) var kept: [TimeInterval] = []
        private var longest: TimeInterval = -.infinity
        private var stride = 1

        public init() {}

        public mutating func add(_ sample: TimeInterval) {
            if count % stride == 0 {
                kept.append(sample)
                if kept.count == Self.limit {
                    kept = Swift.stride(from: 0, to: kept.count, by: 2).map { kept[$0] }
                    stride *= 2
                }
            }
            count += 1
            longest = max(longest, sample)
        }

        public var summary: DelaySummary? {
            guard var summary = DelaySummary.summary(kept) else { return nil }
            summary.samples = count
            summary.maxMs = DelaySummary.millis(longest)
            return summary
        }
    }

    public struct Targets: Codable, Equatable, Sendable {
        public var reports: Int
        public var lastMbps: Double
        public var minMbps: Double
        public var maxMbps: Double
        public var recent: [[Double]]

        public init(reports: Int, lastMbps: Double, minMbps: Double, maxMbps: Double, recent: [[Double]]) {
            self.reports = reports
            self.lastMbps = lastMbps
            self.minMbps = minMbps
            self.maxMbps = maxMbps
            self.recent = recent
        }

        public static let recentLimit = 30

        public init(afterEdit: TimeInterval, mbps: Double) {
            self.init(reports: 1, lastMbps: mbps, minMbps: mbps, maxMbps: mbps, recent: [[afterEdit, mbps]])
        }

        public mutating func add(afterEdit: TimeInterval, mbps: Double) {
            reports += 1
            lastMbps = mbps
            minMbps = min(minMbps, mbps)
            maxMbps = max(maxMbps, mbps)
            recent = (recent + [[afterEdit, mbps]]).suffix(Self.recentLimit)
        }
    }

    public struct Delays: Codable, Equatable, Sendable {
        public var input: DelaySummary?
        public var video: DelaySummary?
        public init(input: DelaySummary? = nil, video: DelaySummary? = nil) {
            self.input = input
            self.video = video
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public var twoWay = false
        public var confirmedTargetMbps: Double?
        public var targets: Targets?
        public var relayDelay = Delays()

        public init(twoWay: Bool = false, confirmedTargetMbps: Double? = nil, targets: Targets? = nil, relayDelay: Delays = Delays()) {
            self.twoWay = twoWay
            self.confirmedTargetMbps = confirmedTargetMbps
            self.targets = targets
            self.relayDelay = relayDelay
        }
    }

    public struct Network: Codable, Equatable, Sendable {
        public var interface: String
        public var ps5IP: String
        public var portalIP: String

        public init(interface: String, ps5IP: String, portalIP: String) {
            self.interface = interface
            self.ps5IP = ps5IP
            self.portalIP = portalIP
        }
    }

    public var state: State
    public var enabled: Bool
    public var profile: BitrateProfile
    public var confirm: Bool
    public var inPath: Bool
    public var counts = Counts()
    public var lastSearch: Date?
    public var lastEdit: Date?
    public var lastRelease: Date?
    public var lastUnmatched: Date?
    public var unmatchedSizes: [Int] = []
    public var network: Network?
    public var ps5MAC: String
    public var portalMAC: String
    public var adapterMAC: String
    public var session = Session()
    public var error: String?
    public var legacyServiceLoaded = false
    public var needsSetup: Bool?
    public var onWiFi: Bool?
    public var keepAwake: Bool?
    public var setupProgress: String?
    public var buildVersion: String
    public var startedAt: Date

    public init(state: State, enabled: Bool, profile: BitrateProfile, confirm: Bool, inPath: Bool = false, counts: Counts = Counts(),
                lastSearch: Date? = nil, lastEdit: Date? = nil, lastRelease: Date? = nil, lastUnmatched: Date? = nil,
                unmatchedSizes: [Int] = [], network: Network? = nil, ps5MAC: String = "", portalMAC: String = "", adapterMAC: String = "",
                session: Session = Session(), error: String? = nil, legacyServiceLoaded: Bool = false, needsSetup: Bool? = nil,
                onWiFi: Bool? = nil, keepAwake: Bool? = nil, setupProgress: String? = nil, buildVersion: String,
                startedAt: Date) {
        self.state = state
        self.enabled = enabled
        self.profile = profile
        self.confirm = confirm
        self.inPath = inPath
        self.counts = counts
        self.lastSearch = lastSearch
        self.lastEdit = lastEdit
        self.lastRelease = lastRelease
        self.lastUnmatched = lastUnmatched
        self.unmatchedSizes = unmatchedSizes
        self.network = network
        self.ps5MAC = ps5MAC
        self.portalMAC = portalMAC
        self.adapterMAC = adapterMAC
        self.session = session
        self.error = error
        self.legacyServiceLoaded = legacyServiceLoaded
        self.needsSetup = needsSetup
        self.onWiFi = onWiFi
        self.keepAwake = keepAwake
        self.setupProgress = setupProgress
        self.buildVersion = buildVersion
        self.startedAt = startedAt
    }

    public var missedBoost: Date? {
        guard let missed = lastUnmatched else { return nil }
        if let edit = lastEdit, edit > missed { return nil }
        return missed
    }

    /// The bitrate the user has on, or "off". The relay keeps trying to run while it waits or reports an error, so only
    /// `enabled` says off. Before setup there is nothing to boost yet.
    public var choice: String {
        enabled && needsSetup != true ? profile.rawValue : "off"
    }

    /// Whether choosing this would change nothing. A bitrate that isn't running yet can be chosen again to start it now.
    public func isInEffect(_ choice: String) -> Bool {
        self.choice == choice && (choice == "off" || state == .running)
    }

    /// The settings to save when only the devices were edited: Off, the bitrate and the switches stay as the relay has
    /// them now. First setup leaves the boost off until a bitrate is picked, as automatic setup does.
    public func settings(withDevicesFrom edited: RelaySettings) -> RelaySettings {
        RelaySettings(enabled: choice != "off", profile: profile, confirm: confirm, ps5IP: edited.ps5IP, ps5MAC: edited.ps5MAC,
                      portalIP: edited.portalIP, portalMAC: edited.portalMAC, adapterMAC: edited.adapterMAC, keepAwake: keepAwake)
    }

    /// Whether an app should ask this relay to make way for its own build: only the installed app, only for a newer
    /// build, and only once for each build the relay runs.
    public func shouldRestart(forApp build: String, installed: Bool, alreadyAsked: String?) -> Bool {
        installed && !inPath && alreadyAsked != buildVersion
            && buildVersion.compare(build, options: .numeric) == .orderedAscending
    }

    public static func missedBoost(unmatched: Date?, edited: Date?) -> Date? {
        guard let missed = unmatched else { return nil }
        if let edited, edited > missed { return nil }
        return missed
    }
}

public extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

public enum RelayCoding {
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

public struct RelayReply: Codable, Equatable, Sendable {
    public var status: RelayStatus?
    public var error: String?
    public init(status: RelayStatus? = nil, error: String? = nil) {
        self.status = status
        self.error = error
    }
}

@objc public protocol RelayProtocol {
    func status(clientBuild: String, withReply: @escaping @Sendable (Data) -> Void)
    func update(_ settings: Data, withReply: @escaping @Sendable (Data) -> Void)
    func restart(withReply: @escaping @Sendable (Bool) -> Void)
    func detect(seconds: Int, withReply: @escaping @Sendable (Data) -> Void)
}
