import Foundation
import PortalCore

public final class RelayController: @unchecked Sendable {
    public struct Dependencies {
        public var store: SettingsStore
        public var environment: any NetworkEnvironment
        public var transport: any PacketTransport
        public var timeline: any Timeline
        public var legacy: LegacyService
        public var offThread: @Sendable (@escaping @Sendable () -> Void) -> Void
        public var log: @Sendable (String) -> Void
        public var changed: @Sendable () -> Void
        public var locator: any DeviceLocator

        public init(store: SettingsStore, environment: any NetworkEnvironment, transport: any PacketTransport, timeline: any Timeline,
                    legacy: LegacyService, offThread: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
                    log: @escaping @Sendable (String) -> Void, changed: @escaping @Sendable () -> Void,
                    locator: (any DeviceLocator)? = nil) {
            self.store = store
            self.environment = environment
            self.transport = transport
            self.timeline = timeline
            self.legacy = legacy
            self.offThread = offThread
            self.log = log
            self.changed = changed
            self.locator = locator ?? NetworkLocator(transport: transport, timeline: timeline)
        }
    }

    public private(set) var settings: RelaySettings
    public private(set) var state: RelayStatus.State = .waiting
    public private(set) var error: String?
    public private(set) var needsSetup = false
    public private(set) var snapshot = RelayEngine.Snapshot()
    public private(set) var onWiFi = false
    public var relayMAC: MACAddress? { adapter?.mac }
    public var addressWatchEvery: TimeInterval = 5
    public var unreachableFor: TimeInterval = 600
    public var lookAgainAfter: TimeInterval = 15
    private var unreachable: [String: TimeInterval] = [:]
    private var lookingLogged = false
    private var probingBetter = false
    private struct Sighting<Device> {
        var device: Device
        var at: TimeInterval
    }
    private var seenConsoles: [Sighting<Discovery.Console>] = []
    private var seenSearchers: [Sighting<Detection.Searcher>] = []
    public var forgetDevicesAfter: TimeInterval = 120
    private var setupProgress: String?
    public var setupListen: TimeInterval = 10
    public private(set) var legacyLoaded = false
    public let startedAt = Date()
    private let deps: Dependencies
    // Stays set until its last repair is out, also after a failure; nothing starts, exits or sleeps before then.
    private var engine: RelayEngine?
    private var peer: PeerState?
    private var portalHint: IPv4Address?
    private var asleep = false
    // Whether the start under way may replace the old service: only one asked for by a person or by launching may.
    private var migrating = false
    private var adapter: WiredAdapter?
    private var generation = 0
    private var failures = 0
    private var shuttingDown = false
    private var hadSavedSettings: Bool

    public init(dependencies: Dependencies, saved settings: RelaySettings?) {
        self.deps = dependencies
        self.settings = (settings ?? .defaults).withoutUnusableAddresses
        self.hadSavedSettings = settings != nil
    }

    // MARK: - Lifecycle

    public func start() {
        guard settings.enabled else {
            state = .disabled
            deps.log("Boost off.")
            return
        }
        startEngine(migrating: true)
    }

    public func apply(_ requested: RelaySettings) -> String? {
        if let problem = requested.problem { return problem }
        let next = requested.normalized
        let previous = settings
        do {
            try deps.store.save(next)
        } catch {
            return "The settings could not be saved: \(error)"
        }
        settings = next
        hadSavedSettings = true
        needsSetup = false
        setupProgress = nil
        forgetSightings()
        error = nil
        failures = 0
        let networkChanged = previous.ps5MAC != next.ps5MAC || previous.portalMAC != next.portalMAC || previous.adapterMAC != next.adapterMAC

        if !next.enabled {
            stopEngine()
        } else if let engine, engine.running {
            if networkChanged {
                stopEngine()
            } else {
                engine.apply(profile: next.profile, confirm: next.confirm)
                deps.changed()
            }
        } else {
            startEngine(migrating: true)
        }
        return nil
    }

    public func stopForExit(completion: @escaping @Sendable () -> Void) {
        shuttingDown = true
        stopEngine(then: completion)
    }

    public func prepareForSleep(completion: @escaping @Sendable () -> Void) {
        asleep = true
        if engine != nil { deps.log("This Mac is going to sleep. Stepping out until it wakes.") }
        stopEngine(then: completion)
    }

    public func wake() {
        guard asleep else { return }
        asleep = false
        guard settings.enabled, !shuttingDown else { return }
        deps.log("This Mac woke. Starting the relay again.")
        startEngine()
    }

    public func status(buildVersion: String) -> RelayStatus {
        RelayStatus(
            state: state, enabled: settings.enabled, profile: settings.profile, confirm: settings.confirm,
            inPath: engine?.inPath ?? false, counts: snapshot.counts,
            lastSearch: snapshot.lastSearch, lastEdit: snapshot.lastEdit, lastRelease: snapshot.lastRelease, lastUnmatched: snapshot.lastUnmatched,
            unmatchedSizes: snapshot.unmatchedSizes,
            network: peer.map { RelayStatus.Network(interface: $0.interface, ps5IP: $0.ps5IP.description, portalIP: $0.portalIP.description) }
                ?? RelayStatus.Network(interface: adapter?.name ?? "", ps5IP: settings.ps5IP, portalIP: settings.portalIP),
            ps5MAC: settings.ps5MAC, portalMAC: settings.portalMAC, adapterMAC: settings.adapterMAC,
            session: snapshot.session, error: error, legacyServiceLoaded: legacyLoaded, needsSetup: needsSetup,
            onWiFi: onWiFi, keepAwake: settings.keepAwake == true, setupProgress: needsSetup ? setupProgress : nil, buildVersion: buildVersion, startedAt: startedAt)
    }

    // MARK: - Starting

    private func startEngine(migrating: Bool = false) {
        if migrating { self.migrating = true }
        error = nil
        startWhenReady()
    }

    // While an engine is still leaving, `engineLeft` starts the next one; while the Mac sleeps, `wake` does.
    private func startWhenReady() {
        generation += 1
        let mine = generation
        state = .waiting
        deps.changed()
        guard engine == nil, !asleep else { return }
        deps.offThread { [weak self] in
            guard let self else { return }
            let loaded = self.deps.legacy.relayLoaded
            self.deps.timeline.schedule(after: 0) { [weak self] in
                guard let self, self.generation == mine, !self.shuttingDown else { return }
                self.legacyLoaded = loaded
                self.prepare()
            }
        }
    }

    // Every stop goes through here, and every ending, a failure's too, through `engineLeft`.
    private func stopEngine(then completion: @escaping @Sendable () -> Void = {}) {
        generation += 1
        guard engine != nil else {
            engineLeft()
            completion()
            return
        }
        state = .waiting
        deps.changed()
        whenEngineLeaves(completion)
    }

    private func whenEngineLeaves(_ completion: @escaping @Sendable () -> Void = {}) {
        guard let engine else { return completion() }
        engine.stop { [weak self] in
            if let self, self.engine === engine {
                self.engine = nil
                self.engineLeft()
            }
            completion()
        }
    }

    // Acts on the settings as they are now, which may have changed since the engine began to leave.
    private func engineLeft() {
        deps.legacy.releaseLock()
        guard !shuttingDown else { return }
        if !settings.enabled {
            if state != .disabled { deps.log("Boost off.") }
            state = .disabled
            deps.changed()
        } else if !asleep, state != .error {
            startWhenReady()
        }
    }

    private func prepare() {
        guard !shuttingDown else { return }
        guard settings.enabled else {
            state = .disabled
            deps.changed()
            return
        }
        let effective = (legacyLoaded && migrating ? merged(deps.legacy.importedSettings()) : nil) ?? settings
        needsSetup = !hadSavedSettings && effective.problem != nil
        if needsSetup {
            state = .waiting
            error = RelaySettings.setupMessage
            deps.log(RelaySettings.setupMessage)
            deps.changed()
            setUpAutomatically(generation)
            return
        }
        if let problem = effective.problem {
            fail("The settings are incomplete. \(problem)")
            return
        }
        guard let ps5 = MACAddress(effective.ps5MAC), let portal = MACAddress(effective.portalMAC) else {
            fail("The settings are incomplete. \(effective.problem ?? "")")
            return
        }
        let candidates = deps.environment.candidates(preferred: MACAddress(effective.adapterMAC))
        guard !candidates.isEmpty else {
            fail("This Mac has no network connection with an IPv4 address.")
            return
        }
        let hints = [IPv4Address(effective.ps5IP), IPv4Address(effective.portalIP)].compactMap { $0 }
        let now = deps.timeline.now()
        let ordered = candidates.filter { (unreachable[key($0)] ?? -.infinity) < now - unreachableFor }
            + candidates.filter { (unreachable[key($0)] ?? -.infinity) >= now - unreachableFor }
        locate(ordered, index: 0, ps5: ps5, portal: portal, hints: hints, effective: effective, mine: generation)
    }

    private func key(_ adapter: WiredAdapter) -> String { "\(adapter.name)|\(adapter.ipv4?.description ?? "")" }

    private func locate(_ candidates: [WiredAdapter], index: Int, ps5: MACAddress, portal: MACAddress, hints: [IPv4Address],
                        effective: RelaySettings, mine: Int) {
        guard index < candidates.count else {
            notFound(candidates, ps5: ps5, portal: portal, effective: effective)
            return
        }
        let adapter = candidates[index]
        deps.locator.locate(ps5: ps5, portal: portal, on: adapter, hints: hints) { [weak self] answer in
            guard let self, self.generation == mine, !self.shuttingDown else { return }
            let found = answer.usable(on: adapter)
            if let ip = found.ps5 {
                self.unreachable[self.key(adapter)] = nil
                self.use(adapter, ps5IP: ip, portalIP: found.portal, verified: true, name: found.ps5Name, effective: effective)
            } else {
                self.unreachable[self.key(adapter)] = self.deps.timeline.now()
                self.locate(candidates, index: index + 1, ps5: ps5, portal: portal, hints: hints, effective: effective, mine: mine)
            }
        }
    }

    private func notFound(_ candidates: [WiredAdapter], ps5: MACAddress, portal: MACAddress, effective: RelaySettings) {
        if let last = IPv4Address(effective.ps5IP), let adapter = candidates.first(where: { $0.canReachDevice(at: last) }) {
            deps.log("The PS5 didn't answer on any connection. Using its last confirmed address \(last) on \(adapter.displayName).")
            use(adapter, ps5IP: last, portalIP: nil, verified: false, name: nil, effective: effective)
            return
        }
        state = .waiting
        error = "Looking for your PS5 (\(ps5)) on this Mac's networks. It needs to be on or in rest mode."
        if !lookingLogged {
            lookingLogged = true
            deps.log(error ?? "")
        }
        deps.changed()
        let mine = generation
        deps.timeline.schedule(after: lookAgainAfter) { [weak self] in
            guard let self, self.generation == mine, self.state == .waiting, self.settings.enabled, !self.shuttingDown else { return }
            self.startEngine()
        }
    }

    private func use(_ adapter: WiredAdapter, ps5IP: IPv4Address, portalIP: IPv4Address?, verified: Bool, name: String?,
                     effective: RelaySettings) {
        guard let ps5 = MACAddress(effective.ps5MAC), let portal = MACAddress(effective.portalMAC) else { return }
        let peer = PeerState(interface: adapter.name, ownMAC: adapter.mac, ps5MAC: ps5, portalMAC: portal,
                             ps5IP: ps5IP, portalIP: portalIP ?? .unspecified)
        if let problem = deps.environment.problem(for: peer) {
            fail(problem)
            return
        }
        lookingLogged = false
        if self.adapter?.name != adapter.name || self.peer?.ps5IP != ps5IP {
            let console = name.map { " (\($0))" } ?? ""
            deps.log("Using \(adapter.displayName) (\(adapter.name)). The PS5\(console) is at \(ps5IP)"
                     + (portalIP.map { ", the Portal at \($0)." } ?? "."))
        }
        onWiFi = adapter.isWireless
        self.adapter = adapter
        self.peer = peer
        portalHint = portalIP == nil ? IPv4Address(effective.portalIP).flatMap {
            adapter.canReachDevice(at: $0) && $0 != ps5IP ? $0 : nil
        } : nil
        if verified, !legacyLoaded { remember(ps5IP: ps5IP, portalIP: portalIP) }
        if legacyLoaded {
            guard migrating else {
                fail("The old Python service is running. This relay stays out of the path until it is stopped.")
                return
            }
            switchOver()
            return
        }
        takeLockAndBegin()
    }

    private func remember(ps5IP: IPv4Address?, portalIP: IPv4Address?) {
        var next = settings
        if let ps5IP { next.ps5IP = ps5IP.description }
        if let portalIP { next.portalIP = portalIP.description }
        next = next.withoutUnusableAddresses
        guard next != settings else { return }
        settings = next
        try? deps.store.save(settings)
        deps.changed()
    }

    private func setUpAutomatically(_ mine: Int) {
        guard needsSetup, generation == mine, !shuttingDown else { return }
        let adapters = deps.environment.candidates(preferred: nil)
        guard !adapters.isEmpty else {
            deps.timeline.schedule(after: lookAgainAfter) { [weak self] in self?.setUpAutomatically(mine) }
            return
        }
        deps.locator.detect(on: adapters, seconds: setupListen) { [weak self] found in
            guard let self, self.needsSetup, self.generation == mine, !self.shuttingDown else { return }
            self.seenConsoles = self.combined(found.consoles, with: self.seenConsoles, by: \.mac)
            self.seenSearchers = self.combined(found.searchers, with: self.seenSearchers, by: \.mac)
            let consoles = self.seenConsoles.map(\.device)
            let ps5s = consoles.filter { $0.type?.uppercased() == "PS5" }
            let portals = self.seenSearchers.map(\.device).filter { searcher in
                searcher.mac.isSonyInteractive && !searcher.mac.isLocallyAdministered
                    && !consoles.contains { $0.mac == searcher.mac }
            }
            let portal = portals.count == 1 ? portals.first : nil
            if ps5s.count == 1, let ps5 = ps5s.first, let portal {
                var adopted = self.settings
                adopted.ps5MAC = ps5.mac.description
                adopted.ps5IP = ps5.ip.description
                adopted.portalMAC = portal.mac.description
                adopted.portalIP = portal.ip.description
                adopted.enabled = false
                self.deps.log("Found the PS5\(ps5.name.map { " (\($0))" } ?? "") at \(ps5.ip) and the Portal at \(portal.ip). "
                              + "Choose a bitrate in the menu to start.")
                self.setupProgress = nil
                guard let problem = self.apply(adopted) else { return }
                self.deps.log("The devices found could not be saved: \(problem)")
                self.forgetSightings()
                self.deps.timeline.schedule(after: self.lookAgainAfter) { [weak self] in self?.setUpAutomatically(mine) }
                return
            }
            let progress: String
            switch (ps5s.count, portals.count) {
            case (0, _): progress = "Looking for your PS5. Turn it on or leave it in rest mode, with Remote Play on."
            case (2..., _): progress = "Found \(ps5s.count) PS5 consoles. Choose yours with Detect in Settings."
            case (_, 2...): progress = "More than one device searched for a PS5. Choose your Portal with Detect in Settings."
            default: progress = "Found \(ps5s[0].name ?? "your PS5"). Start a connection on your Portal to finish setup."
            }
            if progress != self.setupProgress {
                self.setupProgress = progress
                self.deps.log(progress)
                self.deps.changed()
            }
            self.setUpAutomatically(mine)
        }
    }

    // The latest round comes first, so at the limit the devices heard least recently are the ones dropped.
    private func combined<Device>(_ found: [Device], with seen: [Sighting<Device>], by mac: (Device) -> MACAddress) -> [Sighting<Device>] {
        let now = deps.timeline.now()
        let again = Set(found.map(mac))
        let earlier = seen.filter { !again.contains(mac($0.device)) && now - $0.at < forgetDevicesAfter }
        return Array((found.map { Sighting(device: $0, at: now) } + earlier).prefix(Detection.limit))
    }

    private func forgetSightings() {
        seenConsoles = []
        seenSearchers = []
    }

    public func detect(seconds: TimeInterval, completion: @escaping @Sendable (Detection) -> Void) {
        let adapters = deps.environment.candidates(preferred: MACAddress(settings.adapterMAC))
        guard !adapters.isEmpty else {
            deps.timeline.schedule(after: 0) { completion(Detection()) }
            return
        }
        deps.locator.detect(on: adapters, seconds: seconds, completion: completion)
    }

    private func switchOver() {
        deps.log("The old Python service is installed. Switching over to the built-in relay.")
        // Saved first: once the old service is gone, a relay that starts again no longer imports its settings.
        adopt(deps.legacy.importedSettings())
        let mine = generation
        deps.offThread { [weak self] in
            guard let self else { return }
            do {
                try self.deps.legacy.retire()
                self.deps.timeline.schedule(after: 0) { [weak self] in
                    guard let self, self.generation == mine, !self.shuttingDown else { return }
                    self.legacyLoaded = false
                    self.takeLockAndBegin()
                }
            } catch let problem {
                self.deps.timeline.schedule(after: 0) { [weak self] in
                    guard let self, self.generation == mine else { return }
                    self.legacyLoaded = self.deps.legacy.relayLoaded
                    self.fail("\(problem)")
                }
            }
        }
    }

    private func adopt(_ imported: RelaySettings?) {
        guard let adopted = merged(imported) else { return }
        settings = adopted
        hadSavedSettings = true
        try? deps.store.save(settings)
    }

    private func merged(_ imported: RelaySettings?) -> RelaySettings? {
        guard let imported, !hadSavedSettings else { return nil }
        return RelaySettings(enabled: settings.enabled, profile: imported.profile, confirm: imported.confirm, ps5IP: imported.ps5IP,
                             ps5MAC: imported.ps5MAC, portalIP: imported.portalIP, portalMAC: imported.portalMAC, adapterMAC: imported.adapterMAC,
                             keepAwake: settings.keepAwake)
    }

    private func takeLockAndBegin() {
        do {
            try deps.legacy.takeLock()
        } catch {
            fail("\(error)")
            return
        }
        begin()
    }

    private func begin() {
        guard let peer else { return }
        var timing = RelayEngine.Timing()
        if onWiFi { timing.confirmReports = 1 }
        let engine = RelayEngine(
            profile: settings.profile, confirm: settings.confirm, state: peer, ownIP: adapter?.ipv4,
            transport: deps.transport, timeline: deps.timeline,
            events: .init(
                log: deps.log,
                changed: { [weak self] snapshot in self?.engineChanged(snapshot) },
                failed: { [weak self] reason in self?.engineFailed(reason) },
                checkHealth: { [weak self] in self?.health() },
                learnedPortal: { [weak self] ip in self?.learnedPortal(ip) },
                lostPS5Address: { [weak self] in self?.lostPS5Address() },
                ps5StoppedAnswering: { [weak self] reason in self?.ps5StoppedAnswering(reason) }),
            timing: timing,
            onLink: { [adapter] ip in adapter?.reaches(ip) ?? false },
            portalHint: portalHint)
        self.engine = engine
        migrating = false
        state = .running
        error = nil
        failures = 0
        engine.start()
        deps.changed()
        watchAddresses(generation)
    }

    private func learnedPortal(_ ip: IPv4Address) {
        peer?.portalIP = ip
        remember(ps5IP: nil, portalIP: ip)
    }

    private func watchAddresses(_ mine: Int) {
        deps.timeline.schedule(after: addressWatchEvery) { [weak self] in
            guard let self, self.generation == mine, self.engine?.running == true, let current = self.adapter else { return }
            // SystemConfiguration can stall; never ask while a stream depends on this queue.
            guard self.engine?.inPath != true else {
                self.watchAddresses(mine)
                return
            }
            let live = self.deps.environment.candidates(preferred: nil).first { $0.name == current.name }
            let changed = live.map { $0.mac != current.mac || $0.ipv4 != current.ipv4 } ?? false
            guard changed, let live else {
                self.watchAddresses(mine)
                return
            }
            self.deps.log("\(live.displayName) changed its address to \(live.mac) (\(live.ipv4?.description ?? "no IPv4")). Restarting the relay on it.")
            self.stopEngine()
        }
    }

    // MARK: - While running

    private func engineChanged(_ snapshot: RelayEngine.Snapshot) {
        self.snapshot = snapshot
        deps.changed()
    }

    private func lostPS5Address() {
        guard !settings.ps5IP.isEmpty else { return }
        settings.ps5IP = ""
        try? deps.store.save(settings)
    }

    private func ps5StoppedAnswering(_ reason: String) {
        guard engine?.running == true else { return }
        stopEngine()
        error = reason
        deps.changed()
    }

    private func engineFailed(_ reason: String) {
        fail(reason)
        whenEngineLeaves()
    }

    private func fail(_ reason: String) {
        migrating = false
        state = .error
        error = reason
        deps.log("ERROR: \(reason)")
        deps.changed()
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard settings.enabled, !shuttingDown else { return }
        failures += 1
        let delay = min(60, 5 * pow(2, Double(min(failures, 4) - 1)))
        let mine = generation
        deps.timeline.schedule(after: delay) { [weak self] in
            guard let self, self.generation == mine, self.state == .error, self.settings.enabled else { return }
            self.startEngine()
        }
    }

    private func health() -> String? {
        let mine = generation
        deps.offThread { [weak self] in
            guard let self else { return }
            let loaded = self.deps.legacy.relayLoaded
            self.deps.timeline.schedule(after: 0) { [weak self] in self?.legacyCameBack(loaded, mine) }
        }
        if let current = adapter, !probingBetter, let ps5 = MACAddress(settings.ps5MAC), let portal = MACAddress(settings.portalMAC) {
            let now = deps.timeline.now()
            let candidates = deps.environment.candidates(preferred: MACAddress(settings.adapterMAC))
            if let rank = candidates.firstIndex(where: { $0.name == current.name }),
               let better = candidates[..<rank].first(where: { (unreachable[key($0)] ?? -.infinity) < now - unreachableFor }) {
                probingBetter = true
                let hints = [IPv4Address(settings.ps5IP), IPv4Address(settings.portalIP)].compactMap { $0 }
                deps.timeline.schedule(after: 0) { [weak self] in
                    guard let self else { return }
                    self.deps.locator.locate(ps5: ps5, portal: portal, on: better, hints: hints) { [weak self] answer in
                        guard let self else { return }
                        self.probingBetter = false
                        guard self.generation == mine, self.engine?.running == true else { return }
                        guard answer.usable(on: better).ps5 != nil else {
                            self.unreachable[self.key(better)] = self.deps.timeline.now()
                            return
                        }
                        guard self.engine?.inPath != true else { return }
                        self.deps.log("\(better.displayName) (\(better.name)) reaches the PS5. Moving the relay to it.")
                        self.stopEngine()
                    }
                }
            }
        }
        return peer.flatMap { deps.environment.problem(for: $0) }
    }

    private func legacyCameBack(_ loaded: Bool, _ mine: Int) {
        guard mine == generation else { return }
        legacyLoaded = loaded
        guard loaded, engine?.running == true else {
            if loaded { deps.changed() }
            return
        }
        deps.log("The old service was started. Stepping out and turning the built-in relay off.")
        settings.enabled = false
        try? deps.store.save(settings)
        stopEngine()
        error = "The old service was started, so the built-in relay turned itself off. Choose a bitrate to switch back."
        deps.changed()
    }
}
