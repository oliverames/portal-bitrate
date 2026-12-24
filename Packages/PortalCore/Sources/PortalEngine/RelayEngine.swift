import Foundation
import PortalCore

public final class RelayEngine: @unchecked Sendable {
    public struct Events {
        public var log: @Sendable (String) -> Void
        public var changed: @Sendable (Snapshot) -> Void
        public var failed: @Sendable (String) -> Void
        public var checkHealth: @Sendable () -> String?
        public var learnedPortal: @Sendable (IPv4Address) -> Void
        public var lostPS5Address: @Sendable () -> Void
        public var ps5StoppedAnswering: @Sendable (String) -> Void

        public init(log: @escaping @Sendable (String) -> Void = { _ in }, changed: @escaping @Sendable (Snapshot) -> Void = { _ in },
                    failed: @escaping @Sendable (String) -> Void = { _ in }, checkHealth: @escaping @Sendable () -> String? = { nil },
                    learnedPortal: @escaping @Sendable (IPv4Address) -> Void = { _ in },
                    lostPS5Address: @escaping @Sendable () -> Void = {},
                    ps5StoppedAnswering: @escaping @Sendable (String) -> Void = { _ in }) {
            self.log = log
            self.changed = changed
            self.failed = failed
            self.checkHealth = checkHealth
            self.learnedPortal = learnedPortal
            self.lostPS5Address = lostPS5Address
            self.ps5StoppedAnswering = ps5StoppedAnswering
        }
    }

    public struct Snapshot: Sendable, Equatable {
        public var inPath = false
        public var counts = RelayStatus.Counts()
        public var lastSearch: Date?
        public var lastEdit: Date?
        public var lastRelease: Date?
        public var lastUnmatched: Date?
        public var unmatchedSizes: [Int] = []
        public var session = RelayStatus.Session()
        public init() {}

        public var missedBoost: Date? { RelayStatus.missedBoost(unmatched: lastUnmatched, edited: lastEdit) }
    }

    public struct Timing: Sendable {
        public var step = StepOut.Timing()
        public var confirmLimit: TimeInterval = 15
        public var confirmReports = 3
        public var boostedTarget: Double = 40e6
        public var stockTarget: Double = 25e6
        public var unmatchedStream = 40
        public var tick: TimeInterval = 0.02
        public var healthEvery: TimeInterval = 30
        public var publishEvery: TimeInterval = 1
        // What packets may cause at once, well above a normal startup: status updates in each `publishEvery`, counted
        // apart for entering or leaving the path, changes of the Portal's address in 10 s, and log lines a minute.
        public var promptPublishes = 5
        public var pathPublishes = 6
        public var addressChanges = 3
        public var packetLogLines = 60
        public var probeSeconds: TimeInterval = 1
        public var silentChecksBeforeRelocating = 3
        public var startupRepairDelays: [TimeInterval] = [0, 0.1, 0.2, 1.2, 1.5]
        public var stopRepairsToPS5: [TimeInterval] = [0, 0.05, 0.1]
        public var stopRepairsToPortal: [TimeInterval] = [0, 0.1, 0.2, 0.3, 0.4]
        // Linux ignores an ARP change within a second of learning the address (ARP locktime), so repairs repeat after it.
        public var lateRepairs: [TimeInterval] = [1.2, 1.5]
        public var lockWindow: TimeInterval = 2

        public init() {}
    }

    struct Session {
        var targets: RelayStatus.Targets?
        var inputDelays = RelayStatus.DelaySamples()
        var videoDelays = RelayStatus.DelaySamples()
        var confirmed: Double?
        var editedAt: TimeInterval?
    }

    private struct RateLimit {
        let limit: Int
        let window: TimeInterval
        private var began: TimeInterval = -.infinity
        private var used = 0

        init(_ limit: Int, in window: TimeInterval) {
            self.limit = limit
            self.window = window
        }

        mutating func allows(_ now: TimeInterval) -> Bool {
            if now - began >= window {
                began = now
                used = 0
            }
            guard used < limit else { return false }
            used += 1
            return true
        }
    }

    // Stopping lasts until the last repair is out: the relay still forwards then, and nothing may exit or sleep.
    private enum Phase { case idle, running, stopping, stopped }

    public let timing: Timing
    public private(set) var snapshot = Snapshot()
    private var phase = Phase.idle
    public var running: Bool { phase == .running }
    /// Always current, while `snapshot` can be a moment behind.
    public var inPath: Bool { step.armed }

    public private(set) var state: PeerState
    private let ownIP: IPv4Address?
    private let transport: any PacketTransport
    private let timeline: any Timeline
    private let events: Events
    private var profile: BitrateProfile
    private var confirm: Bool
    private var edit: StartupEdit
    private var step: StepOut
    private var handle: (any CaptureHandle)?
    private var probe: (any CaptureHandle)?
    private var tickScheduled = false
    private var failed = false
    private var publishedAt: TimeInterval = -.infinity
    private var publishPending = false
    private var publishTimerSet = false
    private var publishLimit: RateLimit
    private var pathPublishLimit: RateLimit
    private var addressLimit: RateLimit
    private var logLimit: RateLimit
    private var logLinesLeftOut = 0
    private var stopCompletions: [@Sendable () -> Void] = []
    private var searchedAt: TimeInterval?
    private var streamPackets = 0
    private var editedSinceSearch = false
    private var sizesSinceSearch: [Int] = []
    private var session = Session()
    private var lastSession = RelayStatus.Session()
    private var ps5Repairs: [TimeInterval] = []
    private var lastRedirectAt: TimeInterval = -.infinity
    private var drainEdits = false
    private var drainForwarded = 0
    private var loggedFieldSize = false

    private let onLink: @Sendable (IPv4Address) -> Bool
    private let portalHint: IPv4Address?

    private var ps5AnsweredCheck = false
    private var ps5EverAnswered = false
    private var silentChecks = 0
    private var relocateIfSilent = false
    private var reportedSilence = false

    public init(profile: BitrateProfile, confirm: Bool, state: PeerState, ownIP: IPv4Address?, transport: any PacketTransport,
                timeline: any Timeline, events: Events, timing: Timing = Timing(),
                onLink: @escaping @Sendable (IPv4Address) -> Bool = { _ in true }, portalHint: IPv4Address? = nil) {
        self.onLink = onLink
        self.portalHint = portalHint
        self.profile = profile
        self.confirm = confirm
        self.state = state
        self.ownIP = ownIP
        self.transport = transport
        self.timeline = timeline
        self.events = events
        self.timing = timing
        self.edit = profile.edit
        self.step = StepOut(timing: timing.step)
        self.publishLimit = RateLimit(timing.promptPublishes, in: timing.publishEvery)
        self.pathPublishLimit = RateLimit(timing.pathPublishes, in: timing.publishEvery)
        self.addressLimit = RateLimit(timing.addressChanges, in: 10)
        self.logLimit = RateLimit(timing.packetLogLines, in: 60)
    }

    public func apply(profile: BitrateProfile, confirm: Bool) {
        self.profile = profile
        self.confirm = confirm
        edit = profile.edit
    }

    public func start() {
        guard phase == .idle else { return }
        do {
            handle = try openMain()
            phase = .running
            for delay in timing.startupRepairDelays {
                timeline.schedule(after: delay) { [weak self] in self?.repairBoth() }
            }
            checkAddresses()
            events.log("Waiting for the Portal to start a connection (profile \(profile.megabits)).")
            scheduleHealthCheck(after: timing.healthEvery)
        } catch {
            fail("Could not capture on \(state.interface): \(error)")
        }
    }

    private func openMain() throws -> any CaptureHandle {
        let handle = try transport.open(interface: state.interface, filter: CaptureFilter.main(state))
        handle.onPacket = { [weak self] frame, capturedAt in self?.handle(frame, capturedAt: capturedAt) }
        handle.onError = { [weak self] reason in self?.fail("The capture on \(self?.state.interface ?? "the adapter") stopped: \(reason)") }
        return handle
    }

    private func reopenMain() {
        guard running, let old = handle else { return }
        do {
            handle = try openMain()
            old.close()
        } catch {
            fail("Could not capture on \(state.interface): \(error)")
        }
    }

    private var portalKnown: Bool { !state.portalIP.isUnspecified }

    private var ps5AddressTaken = false

    private func toPortal(repair: Bool) -> [UInt8]? {
        guard portalKnown else { return nil }
        if ps5AddressTaken, timeline.now() - lastRedirectAt >= timing.lockWindow { return nil }
        return Arp.toPortal(state, repair: repair)
    }
    private func toPS5(repair: Bool) -> [UInt8]? { portalKnown ? Arp.toPS5(state, repair: repair) : nil }

    /// Runs `completion` once the last repair is out, whether this call, an earlier one or a failure began the ending.
    public func stop(completion: @escaping @Sendable () -> Void) {
        switch phase {
        case .idle, .stopped:
            completion()
        case .stopping:
            stopCompletions.append(completion)
        case .running:
            stopCompletions.append(completion)
            leave(repairsToPS5: timing.stopRepairsToPS5, repairsToPortal: timing.stopRepairsToPortal)
        }
    }

    // Every ending goes through here, then through `finish`.
    private func leave(repairsToPS5: [TimeInterval] = [], repairsToPortal: [TimeInterval] = []) {
        phase = .stopping
        probe?.close()
        probe = nil
        let late = timeline.now() - lastRedirectAt < timing.lockWindow ? timing.lateRepairs : []
        if !late.isEmpty {
            events.log("Leaving right after a redirect; repairing again at \(late.map { String(format: "%.1f", $0) }.joined(separator: " and ")) s and forwarding until then.")
        }
        drainEdits = step.armed
        if step.armed {
            lastSession = sessionReport()
            snapshot.lastRelease = Date()
        }
        step = StepOut(timing: timing.step)
        ps5Repairs = []
        session.editedAt = nil
        scheduleRepairs(of: "PS5", toPS5(repair: true), after: repairsToPS5 + late)
        scheduleRepairs(of: "Portal", toPortal(repair: true), after: repairsToPortal + late)
        if snapshot.inPath || publishPending { publish() }
        guard let last = (repairsToPS5 + repairsToPortal + late).max() else {
            finish()
            return
        }
        timeline.schedule(after: last + 0.05) { self.finish() }
    }

    // Holds the engine and the frame, so a repair goes out even if the owner lets go of the engine.
    private func scheduleRepairs(of device: String, _ frame: [UInt8]?, after delays: [TimeInterval]) {
        guard let frame, let handle else { return }
        for delay in delays {
            timeline.schedule(after: delay) {
                do { try handle.send(frame) } catch { self.events.log("Could not repair the \(device)'s path: \(error)") }
            }
        }
    }

    private func finish() {
        phase = .stopped
        if drainForwarded > 0 { events.log("Forwarded \(drainForwarded) frames while repairing.") }
        handle?.close()
        handle = nil
        let completions = stopCompletions
        stopCompletions = []
        completions.forEach { $0() }
    }

    public func handle(_ frame: [UInt8], capturedAt: TimeInterval?) {
        if phase == .stopping {
            guard let result = PacketTransform.transform(frame: frame, state: state, active: drainEdits, edit: edit) else { return }
            try? handle?.send(result.outbound)
            drainForwarded += 1
            return
        }
        guard running else { return }
        let received = timeline.now()

        if frame.count >= 12, frame[6..<12].elementsEqual(state.ps5MAC.bytes) {
            guard let result = PacketTransform.transform(frame: frame, state: state, active: false, edit: edit) else { return }
            forward(result.outbound)
            guard running else { return }
            snapshot.counts.forwardedFromPS5 += 1
            if step.armed {
                session.videoDelays.add(timeline.now() - (capturedAt ?? received))
            }
            if let payload = result.payload, session.editedAt != nil {
                var messages: [PS5Event] = []
                PS5Messages.observe(payload, into: &messages)
                for message in messages {
                    if case .connectionQuality(.varint(let raw)?) = message, let target = UInt64(exactly: raw) {
                        noteTarget(target, at: received)
                    }
                }
            }
            return
        }

        if PacketTransform.isSearch(frame: frame, state: state) {
            learnPortal(from: frame)
            guard running else { return }
            search(at: received)
            return
        }

        guard let result = PacketTransform.outbound(frame: frame, state: state, active: step.armed, edit: edit) else { return }
        forward(result.outbound)
        guard running else { return }
        snapshot.counts.forwarded += 1
        if step.armed {
            session.inputDelays.add(timeline.now() - (capturedAt ?? received))
            if timeline.now() - publishedAt >= timing.publishEvery { publish() }
        }

        if let payload = result.payload, step.armed, !editedSinceSearch, !result.changed, !loggedFieldSize,
           let size = StartupEdit.settingsFieldSize(in: payload) {
            loggedFieldSize = true
            packetLog("Startup request not edited: its settings field is \(size) bytes; the edit accepts \(StartupEdit.fieldSizes.lowerBound)-\(StartupEdit.fieldSizes.upperBound).")
        }

        if let payload = result.payload, step.armed, !editedSinceSearch, !result.changed {
            streamPackets += 1
            if sizesSinceSearch.count < 12 { sizesSinceSearch.append(payload.count) }
            if streamPackets >= timing.unmatchedStream {
                step.unmatched(timeline.now())
                snapshot.counts.unmatchedSessions += 1
                snapshot.lastUnmatched = Date()
                snapshot.unmatchedSizes = sizesSinceSearch
                packetLog("Stream started with no matching startup request; first sizes \(sizesSinceSearch).")
                streamPackets = Int.min
                publishSoon()
            }
        }

        if result.changed {
            editedSinceSearch = true
            ps5Repairs = []
            snapshot.counts.editedRequests += 1
            snapshot.lastEdit = Date()
            let now = timeline.now()
            session.editedAt = now
            if confirm {
                step.twoWay = true
                step.edited(now, hold: timing.confirmLimit, reason: .ps5TargetNotReportedInTime)
            } else {
                step.edited(now)
            }
            let size = result.payload.flatMap(StartupEdit.settingsFieldSize(in:)).map { ", settings field \($0) bytes" } ?? ""
            if let searchedAt {
                packetLog(String(format: "Startup request edited %.1f s after the search", now - searchedAt) + size + ".")
            }
            publishSoon()
        }
    }

    // MARK: - Inside

    private func learnPortal(from frame: [UInt8]) {
        guard let ip = PacketTransform.searchSource(frame: frame), ip.isUnicast, ip != state.portalIP,
              ip != state.ps5IP, ip != ownIP, onLink(ip) else { return }
        if step.armed {
            guard !editedSinceSearch, addressLimit.allows(timeline.now()) else { return }
            stepOutForNewPortalAddress()
            guard running else { return }
        } else {
            guard addressLimit.allows(timeline.now()) else { return }
        }
        let previous = state.portalIP
        state.portalIP = ip
        packetLog("The Portal is at \(ip)" + (previous.isUnspecified ? "." : " now, not \(previous)."))
        reopenMain()
        events.learnedPortal(ip)
    }

    private func stepOutForNewPortalAddress() {
        for _ in 0..<3 {
            if let frame = toPortal(repair: true) { send(frame) }
            if step.twoWay, let frame = toPS5(repair: true) { send(frame) }
        }
        guard running else { return }
        step.startOver()
        ps5Repairs = []
        session.editedAt = nil
        snapshot.lastRelease = Date()
        packetLog("Stepped out (the Portal searched again from a new address); starting over on it.")
    }

    private func search(at now: TimeInterval) {
        snapshot.counts.searches += 1
        snapshot.lastSearch = Date()
        searchedAt = now
        streamPackets = 0
        editedSinceSearch = false
        sizesSinceSearch = []
        loggedFieldSize = false
        session = Session()
        if step.twoWay {
            ps5Repairs = timing.step.repairDelays.map { now + $0 }
        }
        step.twoWay = false
        if step.searched(now) {
            packetLog("Portal is connecting; stepping into the path.")
        }
        publishSoon()
    }

    private func noteTarget(_ raw: UInt64, at received: TimeInterval) {
        guard let editedAt = session.editedAt else { return }
        let mbps = (Double(raw) / 1_000_000).rounded(toPlaces: 1)
        let now = timeline.now()
        let afterEdit = (now - editedAt).rounded(toPlaces: 1)
        session.targets?.add(afterEdit: afterEdit, mbps: mbps)
        let targets = session.targets ?? RelayStatus.Targets(afterEdit: afterEdit, mbps: mbps)
        session.targets = targets
        guard session.confirmed == nil, targets.reports >= timing.confirmReports else { return }
        session.confirmed = mbps
        let accepted = mbps * 1e6 >= acceptedTarget
        packetLog("PS5 \(accepted ? "confirmed" : "did not accept the boost"): target \(mbps) Mbps.")
        step.finish(now, reason: accepted ? .ps5Confirmed : .ps5DidNotAcceptTheBoost)
        publishSoon()
    }

    private var acceptedTarget: Double {
        min(timing.boostedTarget, (timing.stockTarget + Double(profile.megabits) * 1e6) / 2)
    }

    private func tick() {
        tickScheduled = false
        guard running else { return }
        let wasArmed = step.armed
        if let action = step.tick(timeline.now()) {
            if action != .repair { lastRedirectAt = timeline.now() }
            if let frame = toPortal(repair: action == .repair) { send(frame) }
            if action == .repair || step.twoWay, let frame = toPS5(repair: action == .repair) {
                send(frame)
            }
        }
        let now = timeline.now()
        while let at = ps5Repairs.first, now >= at {
            ps5Repairs.removeFirst()
            if let frame = toPS5(repair: true) { send(frame) }
        }
        guard running else { return }
        if wasArmed && !step.armed {
            lastSession = sessionReport()
            snapshot.lastRelease = Date()
            let summary = session.targets.map {
                String(format: " PS5 targets %.1f-%.1f Mbps over %d reports.", $0.minMbps, $0.maxMbps, $0.reports)
            } ?? ""
            packetLog("Stepped out (\(step.releasedBecause?.rawValue ?? "done")); traffic is direct again." + summary)
            if step.releasedBecause == .noSessionStarted || step.releasedBecause == .searchedTooLong {
                relocateIfSilent = true
                if probe == nil { checkAddresses() }
            }
            step.twoWay = false
            session.editedAt = nil
            ps5Repairs = []
            publishSoon()
        }
        scheduleTick()
    }

    private func scheduleTick() {
        guard !tickScheduled else { return }
        let deadlines = [step.nextActionAt, ps5Repairs.first].compactMap { $0 }
        guard let next = deadlines.min() else { return }
        tickScheduled = true
        timeline.schedule(after: min(max(0, next - timeline.now()), timing.tick)) { [weak self] in self?.tick() }
    }

    private func scheduleHealthCheck(after delay: TimeInterval) {
        timeline.schedule(after: delay) { [weak self] in
            guard let self, self.running else { return }
            if self.step.armed || !self.ps5Repairs.isEmpty {
                self.scheduleHealthCheck(after: 1)
                return
            }
            if let problem = self.events.checkHealth() {
                self.fail(problem)
            } else {
                if self.probe == nil { self.checkAddresses() }
                self.scheduleHealthCheck(after: self.timing.healthEvery)
            }
        }
    }

    private func repairBoth() {
        guard running else { return }
        if let frame = toPortal(repair: true) {
            send(frame)
        } else if !portalKnown, let portalHint {
            var hinted = state
            hinted.portalIP = portalHint
            send(Arp.toPortal(hinted, repair: true))
        }
        if let frame = toPS5(repair: true) { send(frame) }
    }

    private func forward(_ frame: [UInt8]) {
        guard running else { return }
        do {
            try handle?.send(frame)
        } catch {
            fail("Could not forward a frame: \(error)")
        }
    }

    private func send(_ frame: [UInt8]) {
        guard running else { return }
        do {
            try handle?.send(frame)
        } catch {
            fail("Could not send: \(error)")
        }
    }

    private func checkAddresses() {
        do {
            let probe = try transport.open(interface: state.interface, filter: CaptureFilter.addressReplies(state))
            self.probe = probe
            probe.onPacket = { [weak self] frame, _ in self?.checkAddressReply(frame) }
            for delay in stride(from: 0.0, to: timing.probeSeconds, by: 0.3) {
                timeline.schedule(after: delay) { [weak self] in
                    guard let self else { return }
                    try? probe.send(Arp.whoHas(self.state.ps5IP, from: self.state.ownMAC, senderIP: self.ownIP))
                    if self.portalKnown { try? probe.send(Arp.whoHas(self.state.portalIP, from: self.state.ownMAC, senderIP: self.ownIP)) }
                }
            }
            timeline.schedule(after: timing.probeSeconds) { [weak self] in
                guard let self, self.probe === probe else { return }
                probe.close()
                self.probe = nil
                self.addressCheckFinished()
            }
        } catch {
            events.log("Could not check who answers for the devices' addresses: \(error)")
        }
    }

    private func checkAddressReply(_ frame: [UInt8]) {
        guard running, let reply = Arp.addresses(in: frame), reply.operation == 2 else { return }
        let ps5 = reply.senderIP == state.ps5IP, portal = reply.senderIP == state.portalIP
        guard ps5 || portal, let sender = reply.senderMAC, sender != state.ownMAC else { return }
        let expected = ps5 ? state.ps5MAC : state.portalMAC
        guard sender != expected else {
            if ps5 { ps5AnsweredCheck = true }
            return
        }
        if ps5 {
            ps5AddressTaken = true
            events.lostPS5Address()
            fail("The PS5's address \(state.ps5IP) now belongs to \(sender). Looking for the PS5 again.")
        } else if !step.armed {
            events.log("The Portal's last address \(state.portalIP) belongs to \(sender) now. Its next connection will show its new one.")
            state.portalIP = .unspecified
            reopenMain()
        }
    }

    private func addressCheckFinished() {
        guard running, !reportedSilence else { return }
        defer {
            ps5AnsweredCheck = false
            relocateIfSilent = false
        }
        if ps5AnsweredCheck {
            ps5EverAnswered = true
            silentChecks = 0
            return
        }
        if ps5EverAnswered { silentChecks += 1 }
        guard relocateIfSilent || silentChecks >= timing.silentChecksBeforeRelocating else { return }
        guard !step.armed else { return }
        reportedSilence = true
        let reason = relocateIfSilent
            ? "The Portal searched but never connected through the PS5's address \(state.ps5IP), which no longer answers. Looking for the PS5 again."
            : "The PS5 stopped answering at \(state.ps5IP). Looking for it again."
        events.log(reason)
        events.ps5StoppedAnswering(reason)
    }

    private func fail(_ reason: String) {
        guard !failed, phase != .stopped else { return }
        failed = true
        events.log("ERROR: \(reason)")
        guard phase != .stopping else { return }
        for _ in 0..<3 {
            if let frame = toPortal(repair: true) { try? handle?.send(frame) }
            if let frame = toPS5(repair: true) { try? handle?.send(frame) }
        }
        leave()
        events.failed(reason)
    }

    private func packetLog(_ line: String) {
        guard logLimit.allows(timeline.now()) else {
            logLinesLeftOut += 1
            return
        }
        if logLinesLeftOut > 0 {
            events.log("\(logLinesLeftOut) lines about connections were left out here.")
            logLinesLeftOut = 0
        }
        events.log(line)
    }

    // Published at once up to a limit, a separate one for entering or leaving the path; past it, one later update shows the last state.
    private func publishSoon() {
        let now = timeline.now()
        let atOnce = step.armed != snapshot.inPath ? pathPublishLimit.allows(now) : !publishPending && publishLimit.allows(now)
        guard !atOnce else { return publish() }
        publishPending = true
        scheduleTick()
        guard !publishTimerSet else { return }
        publishTimerSet = true
        timeline.schedule(after: timing.publishEvery) { [weak self] in
            guard let self else { return }
            self.publishTimerSet = false
            if self.publishPending, self.running { self.publish() }
        }
    }

    private func publish() {
        publishPending = false
        snapshot.inPath = step.armed
        snapshot.session = step.armed || session.editedAt != nil ? sessionReport() : lastSession
        scheduleTick()
        events.changed(snapshot)
        publishedAt = timeline.now()
    }

    private func sessionReport() -> RelayStatus.Session {
        RelayStatus.Session(
            twoWay: step.twoWay,
            confirmedTargetMbps: session.confirmed,
            targets: session.targets,
            relayDelay: RelayStatus.Delays(input: session.inputDelays.summary, video: session.videoDelays.summary)
        )
    }
}
