import Foundation
import Testing
import PortalCore
@testable import PortalEngine

final class FakeLaunchd: LaunchdControl, @unchecked Sendable {
    var loaded: Set<String> = []
    var disabled: Set<String> = []
    private(set) var commands: [[String]] = []
    var failures: [String: LaunchdError] = [:]

    func isLoaded(_ label: String) -> Bool { loaded.contains(label) }

    func isDisabled(_ label: String) -> Bool { disabled.contains(label) }

    @discardableResult
    func run(_ arguments: [String]) throws -> String {
        commands.append(arguments)
        if let failure = failures[arguments[0]] { throw failure }
        let label = arguments[1].replacingOccurrences(of: "system/", with: "")
        switch arguments[0] {
        case "print":
            guard loaded.contains(label) else { throw LaunchdError("Could not find service \(label) in domain for system") }
        case "bootout":
            loaded.remove(label)
        case "disable":
            disabled.insert(label)
        default:
            break
        }
        return ""
    }

    var words: [String] { commands.map { $0[0] } }
}

final class FakeEnvironment: NetworkEnvironment, @unchecked Sendable {
    var adapters: [WiredAdapter]
    var forwarding = false

    init(adapters: [WiredAdapter], forwarding: Bool = false) {
        self.adapters = adapters
        self.forwarding = forwarding
    }

    private(set) var reads = 0
    func wiredAdapters() -> [WiredAdapter] {
        reads += 1
        return adapters
    }

    var wifi: WiredAdapter?
    func wifiAdapter() -> WiredAdapter? { wifi }

    func forwardingEnabled() -> Bool { forwarding }
}

final class FakeLocator: DeviceLocator, @unchecked Sendable {
    let timeline: VirtualTimeline
    var answers: [String: Located] = [:]
    private(set) var asked: [String] = []
    var detection = Detection()
    var delay: TimeInterval = 0.1

    init(timeline: VirtualTimeline) { self.timeline = timeline }

    func locate(ps5: MACAddress, portal: MACAddress, on adapter: WiredAdapter, hints: [IPv4Address],
                completion: @escaping @Sendable (Located) -> Void) {
        asked.append(adapter.name)
        let answer = answers[adapter.name] ?? Located(ps5: hints.first.flatMap { adapter.reaches($0) ? $0 : nil },
                                                       portal: hints.dropFirst().first.flatMap { adapter.reaches($0) ? $0 : nil })
        timeline.schedule(after: delay) { completion(answer) }
    }

    func detect(on adapters: [WiredAdapter], seconds: TimeInterval, completion: @escaping @Sendable (Detection) -> Void) {
        let detection = detection
        timeline.schedule(after: 1) { completion(detection) }
    }
}

final class ControllerHarness: @unchecked Sendable {
    let timeline = VirtualTimeline()
    let transport: FakeTransport
    let launchd = FakeLaunchd()
    let folder: URL
    let settingsURL: URL
    let lockPath: String
    let publicStatus: URL
    let legacy: LegacyService
    private(set) var logs: [String] = []
    private(set) var changes = 0
    let environment: FakeEnvironment
    let locator: FakeLocator
    var controller: RelayController!

    static let adapterMAC = Frames.ownMAC
    static let adapter = WiredAdapter(name: "en5", displayName: "USB LAN", mac: adapterMAC,
                                      addresses: [InterfaceAddress(address: IPv4Address("192.0.2.200")!, netmask: IPv4Address("255.255.255.0")!)])

    static var settings: RelaySettings {
        RelaySettings(profile: .mbps65, confirm: false, ps5IP: "192.0.2.10", ps5MAC: "02:00:00:00:00:02",
                      portalIP: "192.0.2.20", portalMAC: "02:00:00:00:00:03", adapterMAC: adapterMAC.description)
    }

    init(settings: RelaySettings? = ControllerHarness.settings, adapters: [WiredAdapter]? = nil,
         oldServiceInstalled: Bool = false) throws {
        transport = FakeTransport(timeline: timeline)
        locator = FakeLocator(timeline: timeline)
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        settingsURL = folder.appendingPathComponent("new/settings.json")
        lockPath = folder.appendingPathComponent("portal-lab-capture.lock").path
        publicStatus = folder.appendingPathComponent("PortalBitrate/status.json")
        let adapterMAC = settings?.adapterMAC ?? ControllerHarness.adapterMAC.description
        let adapter = WiredAdapter(name: "en5", displayName: "USB LAN", mac: MACAddress(adapterMAC)!,
                                   addresses: [InterfaceAddress(address: IPv4Address("192.0.2.200")!, netmask: IPv4Address("255.255.255.0")!)])
        environment = FakeEnvironment(adapters: adapters ?? [adapter])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        legacy = LegacyService(launchd: launchd, folder: folder.appendingPathComponent("PortalBitrateAuto"), lockPath: lockPath,
                               publicStatus: publicStatus, pause: { _ in })
        if oldServiceInstalled {
            try FileManager.default.createDirectory(at: publicStatus.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let configuration: [String: Any] = ["network": ["interface": "en5", "ps5_ip": "192.0.2.10", "portal_ip": "192.0.2.20"],
                                                "profile": "200", "ps5_mac": "02:00:00:00:00:02", "portal_mac": "02:00:00:00:00:03"]
            try JSONSerialization.data(withJSONObject: configuration).write(to: legacyFolder.appendingPathComponent("auto-config.json"))
            try Data((adapterMAC + "\n").utf8).write(to: legacyFolder.appendingPathComponent("adapter-mac"))
            try Data("{\"confirm\": true}".utf8).write(to: legacyFolder.appendingPathComponent("options.json"))
            try Data("{}".utf8).write(to: publicStatus)
        }
        controller = RelayController(dependencies: .init(
            store: SettingsStore(url: settingsURL), environment: environment, transport: transport, timeline: timeline, legacy: legacy,
            offThread: { $0() }, log: { [weak self] in self?.logs.append($0) }, changed: { [weak self] in self?.changes += 1 },
            locator: locator), saved: settings)
    }

    var legacyFolder: URL { folder.appendingPathComponent("PortalBitrateAuto") }
    var lockText: String? { FileManager.default.contents(atPath: lockPath).flatMap { String(data: $0, encoding: .utf8) } }
    var saved: RelaySettings? { SettingsStore(url: settingsURL).load() }

    func startAndSettle() {
        controller.start()
        timeline.run(until: 0.6)
    }

    func loadOldService() {
        launchd.loaded = [PortalBitrate.legacyLabel, PortalBitrate.legacyHelperLabel]
    }
}

@Suite struct ControllerTests {
    @Test func startsWhenThereIsNoOldService() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.transport.handles.count == 2)
        #expect(h.lockText == "\(getpid())")
        #expect(h.launchd.commands.isEmpty)
        let status = h.controller.status(buildVersion: "12")
        #expect(status.state == .running && status.enabled && status.profile == .mbps65 && !status.confirm)
        #expect(status.network == RelayStatus.Network(interface: "en5", ps5IP: "192.0.2.10", portalIP: "192.0.2.20"))
        #expect(status.buildVersion == "12" && !status.legacyServiceLoaded)
        #expect(h.logs.contains { $0.contains("Waiting for the Portal to start a connection (profile 65).") })
    }

    @Test func aSearchIsHandledEndToEnd() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.timeline.at(1.0) { h.transport.capture(Frames.search) }
        h.timeline.at(1.5) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 1.6)
        #expect(h.controller.state == .running)
        #expect(h.controller.snapshot.inPath)
        #expect(h.controller.snapshot.counts.editedRequests == 1)
        #expect(h.controller.status(buildVersion: "12").inPath)
    }

    @Test func switchesOverFromTheOldServiceOnce() throws {
        let adapter = WiredAdapter(name: "en5", displayName: "USB LAN", mac: ControllerHarness.adapterMAC,
                                   addresses: [InterfaceAddress(address: IPv4Address("192.0.2.200")!, netmask: IPv4Address("255.255.255.0")!)])
        let h = try ControllerHarness(settings: nil, adapters: [adapter], oldServiceInstalled: true)
        h.loadOldService()
        h.startAndSettle()
        #expect(h.launchd.words == ["bootout", "disable", "bootout"])
        #expect(h.launchd.disabled.contains(PortalBitrate.legacyLabel))
        #expect(h.launchd.loaded.isEmpty)
        #expect(h.controller.state == .running)
        #expect(h.controller.settings == RelaySettings(enabled: true, profile: .mbps200, confirm: true, ps5IP: "192.0.2.10",
                                                       ps5MAC: "02:00:00:00:00:02", portalIP: "192.0.2.20",
                                                       portalMAC: "02:00:00:00:00:03", adapterMAC: ControllerHarness.adapterMAC.description))
        #expect(h.saved == h.controller.settings)
        #expect(h.controller.status(buildVersion: "12").profile == .mbps200)
        #expect(h.controller.status(buildVersion: "12").network == RelayStatus.Network(interface: "en5", ps5IP: "192.0.2.10", portalIP: "192.0.2.20"))
        #expect(!FileManager.default.fileExists(atPath: h.publicStatus.path))
        #expect(h.lockText == "\(getpid())")
        #expect(h.logs.contains { $0.contains("Switching over to the built-in relay.") })
        #expect(FileManager.default.fileExists(atPath: h.legacyFolder.appendingPathComponent("auto-config.json").path))
    }

    @Test func settingsChangedHereWinOverTheOldOnes() throws {
        var mine = ControllerHarness.settings
        mine.profile = .mbps100
        mine.confirm = false
        let h = try ControllerHarness(settings: mine, oldServiceInstalled: true)
        h.loadOldService()
        h.startAndSettle()
        #expect(h.controller.settings.profile == .mbps100)
        #expect(h.controller.settings.confirm == false)
    }

    @Test func aFailedDisableIsReportedAndTheRelayRunsBecauseTheOldRelayStopped() throws {
        let h = try ControllerHarness(oldServiceInstalled: true)
        h.loadOldService()
        h.launchd.failures["disable"] = LaunchdError("Operation not permitted")
        h.startAndSettle()
        #expect(h.controller.state == .error)
        #expect(h.controller.error == "Operation not permitted")
        #expect(h.transport.handles.isEmpty)
        #expect(h.lockText == nil)
        h.launchd.failures = [:]
        h.timeline.run(until: 6.5)
        #expect(h.controller.state == .running)
        #expect(!h.launchd.disabled.contains(PortalBitrate.legacyLabel))
        #expect(h.launchd.words.filter { $0 == "disable" }.count == 1)
        h.loadOldService()
        h.timeline.run(until: 37.5)
        #expect(h.controller.state == .disabled)
    }

    @Test func nothingIsTouchedBeforeTheAdapterIsFound() throws {
        let h = try ControllerHarness(adapters: [], oldServiceInstalled: true)
        h.loadOldService()
        h.startAndSettle()
        #expect(h.controller.state == .error)
        #expect(h.controller.error == "This Mac has no network connection with an IPv4 address.")
        #expect(h.launchd.words.allSatisfy { $0 == "print" })
        h.environment.adapters = [ControllerHarness.adapter]
        h.timeline.run(until: 6.5)
        #expect(h.controller.error == "The old Python service is running. This relay stays out of the path until it is stopped.")
        #expect(h.transport.handles.isEmpty)
        #expect(h.controller.apply(h.controller.settings) == nil)
        h.timeline.run(until: 7.0)
        #expect(h.controller.state == .running)
        #expect(h.launchd.disabled.contains(PortalBitrate.legacyLabel))
    }

    static let wifi = WiredAdapter(name: "en0", displayName: "Wi-Fi", mac: MACAddress("f6:00:00:00:00:09")!,
                                   addresses: [InterfaceAddress(address: IPv4Address("192.0.2.82")!, netmask: IPv4Address("255.255.255.0")!)],
                                   isWireless: true)

    @Test func withNoCableTheRelayUsesWiFiAndMovesBackWhenOneReturns() throws {
        var linkDown = ControllerHarness.adapter
        linkDown.addresses = []
        let h = try ControllerHarness(adapters: [linkDown])
        h.environment.wifi = Self.wifi
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.controller.onWiFi)
        let status = h.controller.status(buildVersion: "39")
        #expect(status.onWiFi == true)
        #expect(status.network?.interface == "en0")
        #expect(h.logs.contains("Using Wi-Fi (en0). The PS5 is at 192.0.2.10, the Portal at 192.0.2.20."))
        h.environment.adapters = [ControllerHarness.adapter]
        h.timeline.run(until: 31.5)
        #expect(h.logs.contains("USB LAN (en5) reaches the PS5. Moving the relay to it."))
        #expect(h.controller.state == .running)
        #expect(!h.controller.onWiFi)
        #expect(h.controller.status(buildVersion: "39").network?.interface == "en5")
    }

    @Test func aCableThatDoesntReachThePS5IsPassedOverForWiFi() throws {
        let h = try ControllerHarness()
        h.environment.wifi = Self.wifi
        h.locator.answers["en5"] = Located()
        h.locator.answers["en0"] = Located(ps5: IPv4Address("192.0.2.10")!, portal: nil)
        h.startAndSettle()
        #expect(h.controller.onWiFi)
        #expect(h.locator.asked == ["en5", "en0"])
        h.timeline.run(until: 125)
        #expect(h.locator.asked == ["en5", "en0"])
        #expect(h.controller.onWiFi)
    }

    @Test func aRotatedPrivateWiFiAddressRestartsTheRelayOnTheNewOne() throws {
        let h = try ControllerHarness(adapters: [])
        h.environment.wifi = Self.wifi
        h.startAndSettle()
        #expect(h.controller.relayMAC == Self.wifi.mac)
        var rotated = Self.wifi
        rotated.mac = MACAddress("f6:00:00:00:00:0a")!
        h.environment.wifi = rotated
        h.timeline.run(until: 6)
        #expect(h.logs.contains("Wi-Fi changed its address to f6:00:00:00:00:0a (192.0.2.82). Restarting the relay on it."))
        #expect(h.controller.state == .running)
        #expect(h.controller.onWiFi)
        #expect(h.controller.relayMAC == rotated.mac)
        var again = rotated
        again.mac = MACAddress("f6:00:00:00:00:0b")!
        again.addresses = [InterfaceAddress(address: IPv4Address("192.0.2.83")!, netmask: IPv4Address("255.255.255.0")!)]
        h.environment.wifi = again
        h.timeline.run(until: 13)
        #expect(h.controller.relayMAC == again.mac)
        #expect(h.controller.state == .running)
    }

    @Test func anUnchangedWiFiAddressLeavesTheRelayAlone() throws {
        let h = try ControllerHarness(adapters: [])
        h.environment.wifi = Self.wifi
        h.startAndSettle()
        let handles = h.transport.handles.count
        h.timeline.run(until: 20)
        #expect(h.transport.handles.count == handles)
        #expect(!h.logs.contains { $0.contains("Wi-Fi changed") })
    }

    @Test func forwardingOrADifferentNetworkStopsTheRelay() throws {
        let h = try ControllerHarness()
        h.environment.forwarding = true
        h.startAndSettle()
        #expect(h.controller.error == "IPv4 forwarding is on for this Mac. The relay must be the only thing moving packets.")
        #expect(h.transport.handles.isEmpty)
        h.environment.forwarding = false
        h.timeline.run(until: 6.5)
        #expect(h.controller.state == .running)
        h.environment.forwarding = true
        h.timeline.run(until: 37.5)
        #expect(h.controller.state == .error)
        #expect(h.controller.error == "IPv4 forwarding is on for this Mac. The relay must be the only thing moving packets.")
    }

    @Test func aPS5ThatAnswersNowhereIsLookedForAgain() throws {
        var settings = ControllerHarness.settings
        settings.ps5IP = "198.51.100.10"
        let h = try ControllerHarness(settings: settings)
        h.locator.answers["en5"] = Located()
        h.startAndSettle()
        #expect(h.controller.state == .waiting)
        #expect(h.controller.error == "Looking for your PS5 (02:00:00:00:00:02) on this Mac's networks. It needs to be on or in rest mode.")
        #expect(h.transport.handles.isEmpty)
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.44")!, portal: nil)
        h.timeline.run(until: 16)
        #expect(h.controller.state == .running)
        #expect(h.controller.status(buildVersion: "39").network?.ps5IP == "192.0.2.44")
        #expect(h.saved?.ps5IP == "192.0.2.44")
    }

    @Test func aRelayStillLookingForThePS5IsOnUntilItIsTurnedOff() throws {
        var settings = ControllerHarness.settings
        settings.ps5IP = "198.51.100.10"
        let h = try ControllerHarness(settings: settings)
        h.locator.answers["en5"] = Located()
        h.startAndSettle()
        let looking = h.controller.status(buildVersion: "50")
        #expect(looking.state == .waiting && looking.choice == "65")
        #expect(!looking.isInEffect("off"))
        settings.enabled = false
        #expect(h.controller.apply(settings) == nil)
        let off = h.controller.status(buildVersion: "50")
        #expect(off.state == .disabled && off.choice == "off" && off.isInEffect("off"))
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.44")!, portal: nil)
        h.timeline.run(until: 40)
        #expect(h.controller.state == .disabled)
        #expect(h.transport.handles.isEmpty)
    }

    @Test func aPS5ThatDoesntAnswerUsesItsLastConfirmedAddress() throws {
        let h = try ControllerHarness()
        h.locator.answers["en5"] = Located()
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.logs.contains("The PS5 didn't answer on any connection. Using its last confirmed address 192.0.2.10 on USB LAN."))
        #expect(h.controller.status(buildVersion: "39").network?.portalIP == "0.0.0.0")
    }

    @Test func aPortalOnANewAddressIsLearnedFromItsSearchAndKept() throws {
        let h = try ControllerHarness()
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.10")!, portal: nil)
        h.startAndSettle()
        #expect(h.controller.status(buildVersion: "39").network?.portalIP == "0.0.0.0")
        h.transport.capture(Frames.search(from: IPv4Address("192.0.2.77")!), handle: 0)
        h.timeline.run(until: 1)
        #expect(h.logs.contains("The Portal is at 192.0.2.77."))
        #expect(h.controller.status(buildVersion: "39").network?.portalIP == "192.0.2.77")
        #expect(h.saved?.portalIP == "192.0.2.77")
    }

    @Test func aPS5OnANewAddressIsFoundAfterAConnectionThatNeverReachedIt() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        #expect(h.controller.state == .running)
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.44")!, portal: IPv4Address("192.0.2.20")!)
        h.transport.capture(Frames.search, handle: 0)
        h.timeline.run(until: 125)
        #expect(h.logs.contains { $0.contains("never connected through the PS5's address 192.0.2.10") })
        #expect(h.controller.state == .running)
        #expect(h.controller.status(buildVersion: "45").network?.ps5IP == "192.0.2.44")
        #expect(h.saved?.ps5IP == "192.0.2.44")
    }

    @Test func aRestartTellsAPortalThatDidntAnswerWhereThePS5Is() throws {
        let h = try ControllerHarness()
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.10")!, portal: nil)
        h.startAndSettle()
        h.timeline.run(until: 2)
        #expect(h.controller.status(buildVersion: "45").network?.portalIP == "0.0.0.0")
        #expect(tenthsofaSecond(h.transport.kinds.portalRepairs) == [1, 2, 3, 13, 16])
        #expect(h.transport.kinds.ps5Repairs.isEmpty)
    }

    @Test func theAddressWatchLeavesSystemConfigurationAloneInThePath() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.transport.capture(Frames.search, handle: 0)
        h.timeline.run(until: 1)
        #expect(h.controller.snapshot.inPath)
        let reads = h.environment.reads
        h.timeline.run(until: 20)
        #expect(h.environment.reads == reads)
    }

    @Test func sleepStepsOutAndWakeStartsAgain() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.transport.capture(Frames.search, handle: 0)
        h.timeline.run(until: 1)
        #expect(h.controller.snapshot.inPath)
        let slept = Box(false)
        let repairsBefore = h.transport.kinds.portalRepairs.count
        h.controller.prepareForSleep { slept.value = true }
        h.timeline.run(until: 4)
        #expect(slept.value)
        #expect(h.transport.kinds.portalRepairs.count > repairsBefore)
        #expect(h.transport.allClosed)
        #expect(h.lockText == nil)
        #expect(h.logs.contains("This Mac is going to sleep. Stepping out until it wakes."))
        h.controller.wake()
        h.timeline.run(until: 5)
        #expect(h.controller.state == .running)
        #expect(!h.transport.handles.last!.closed)
    }

    @Test func aSearchFromOffTheNetworkOrThisMacIsNotLearned() throws {
        let h = try ControllerHarness()
        h.locator.answers["en5"] = Located(ps5: IPv4Address("192.0.2.10")!, portal: nil)
        h.startAndSettle()
        h.transport.capture(Frames.search(from: IPv4Address("198.51.100.7")!), handle: 0)
        h.transport.capture(Frames.search(from: IPv4Address("192.0.2.200")!), handle: 0)
        h.timeline.run(until: 1)
        #expect(h.controller.status(buildVersion: "39").network?.portalIP == "0.0.0.0")
        #expect(!h.logs.contains { $0.hasPrefix("The Portal is at") })
    }

    @Test func aCableAlwaysComesBeforeWiFiAndThePreferredCableFirst() throws {
        let other = WiredAdapter(name: "en7", displayName: "Thunderbolt Ethernet", mac: MACAddress("02:00:00:00:00:31")!,
                                 addresses: [InterfaceAddress(address: IPv4Address("192.0.2.201")!, netmask: IPv4Address("255.255.255.0")!)])
        let environment = FakeEnvironment(adapters: [ControllerHarness.adapter, other])
        environment.wifi = Self.wifi
        #expect(environment.candidates(preferred: other.mac).map(\.name) == ["en7", "en5", "en0"])
        #expect(environment.candidates(preferred: nil).map(\.name) == ["en5", "en7", "en0"])
        #expect(environment.candidates(preferred: Self.wifi.mac).last?.name == "en0")
    }

    @Test func theSweepAsksHintsFirstThenTheWholeNetworkButNeverThisMac() {
        let targets = NetworkLocator.sweep(ControllerHarness.adapter, hints: [IPv4Address("192.0.2.10")!, IPv4Address("198.51.100.1")!])
        #expect(targets.first == IPv4Address("192.0.2.10")!)
        #expect(targets.count == 253)
        #expect(!targets.contains(IPv4Address("192.0.2.200")!))
        #expect(!targets.contains(IPv4Address("198.51.100.1")!))
        #expect(!targets.contains(IPv4Address("192.0.2.255")!))
        let wide = WiredAdapter(name: "en5", displayName: "USB LAN", mac: ControllerHarness.adapterMAC,
                                addresses: [InterfaceAddress(address: IPv4Address("10.1.2.3")!, netmask: IPv4Address("255.0.0.0")!)])
        let around = NetworkLocator.sweep(wide, hints: [])
        #expect(around.count == 253)
        #expect(around.allSatisfy { $0.bytes.prefix(3) == [10, 1, 2] })
    }

    static func console(_ mac: String, _ ip: String, name: String = "PS5-123", type: String = "PS5") -> Discovery.Console {
        Discovery.Console(mac: MACAddress(mac)!, ip: IPv4Address(ip)!, name: name, type: type)
    }

    @Test func aFreshInstallSetsItselfUpWithOnePS5AndAPortal() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10")]
        seen.searchers = [.init(mac: MACAddress("7a:00:00:00:00:44")!, ip: IPv4Address("192.0.2.44")!, interface: "en5"),
                          .init(mac: MACAddress("c0:15:1b:00:00:03")!, ip: IPv4Address("192.0.2.20")!, interface: "en5")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        #expect(h.saved?.ps5MAC == "78:c8:81:00:00:02")
        #expect(h.saved?.portalMAC == "c0:15:1b:00:00:03")
        #expect(h.saved?.enabled == false)
        #expect(!h.controller.needsSetup)
        #expect(h.controller.state == .disabled)
        #expect(h.logs.contains("Found the PS5 (PS5-123) at 192.0.2.10 and the Portal at 192.0.2.20. Choose a bitrate in the menu to start."))
    }

    @Test func setupWaitsForThePortalAndForAChoiceBetweenConsoles() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10", name: "Living Room")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        #expect(h.controller.needsSetup)
        #expect(h.controller.status(buildVersion: "41").setupProgress == "Found Living Room. Start a connection on your Portal to finish setup.")
        seen.searchers = [.init(mac: MACAddress("7a:00:00:00:00:44")!, ip: IPv4Address("192.0.2.44")!, interface: "en5")]
        seen.consoles.append(Self.console("78:c8:81:00:00:09", "192.0.2.11", name: "Den"))
        h.locator.detection = seen
        h.timeline.run(until: 6)
        #expect(h.controller.needsSetup)
        #expect(h.saved == nil)
        #expect(h.controller.status(buildVersion: "41").setupProgress == "Found 2 PS5 consoles. Choose yours with Detect in Settings.")
    }

    @Test func setupForgetsAConsoleThatNoLongerAnswers() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10"), Self.console("78:c8:81:00:00:09", "192.0.2.11")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        seen.consoles.removeLast()
        seen.searchers = [.init(mac: MACAddress("c0:15:1b:00:00:03")!, ip: IPv4Address("192.0.2.20")!, interface: "en5")]
        h.locator.detection = seen
        h.timeline.run(until: 60)
        #expect(h.controller.needsSetup)
        #expect(h.controller.status(buildVersion: "41").setupProgress == "Found 2 PS5 consoles. Choose yours with Detect in Settings.")
        h.timeline.run(until: 130)
        #expect(!h.controller.needsSetup)
        #expect(h.saved?.ps5MAC == "78:c8:81:00:00:02")
    }

    @Test func setupKeepsABoundedNumberOfDevicesAcrossRounds() throws {
        let h = try ControllerHarness(settings: nil)
        h.startAndSettle()
        for round in 0..<5 {
            var seen = Detection()
            seen.consoles = (0..<30).map { Self.console(String(format: "78:c8:81:00:%02x:%02x", round, $0), "192.0.2.\($0 + 1)") }
            h.locator.detection = seen
            h.timeline.run(until: 2 + Double(round))
        }
        #expect(h.controller.status(buildVersion: "41").setupProgress == "Found \(Detection.limit) PS5 consoles. Choose yours with Detect in Settings.")
    }

    static func answer(from mac: MACAddress) -> [UInt8] {
        Frames.udp(source: mac, destination: Frames.ownMAC, from: IPv4Address("192.0.2.10")!, to: IPv4Address("192.0.2.200")!,
                   sourcePort: 9302, destinationPort: 9303, payload: Array("HTTP/1.1 200 Ok\nhost-type:PS5\nhost-name:PS5-123\n".utf8))
    }

    @Test func detectionLeavesOutThisMacAndStopsAtItsLimit() {
        let timeline = VirtualTimeline()
        let transport = FakeTransport(timeline: timeline)
        let found = Box<Detection?>(nil)
        NetworkLocator(transport: transport, timeline: timeline).detect(on: [ControllerHarness.adapter], seconds: 5) { found.value = $0 }
        transport.capture(Self.answer(from: Frames.ownMAC))
        for index in 0..<100 { transport.capture(Self.answer(from: MACAddress(bytes: [0x78, 0xc8, 0x81, 0, 0, UInt8(index)])!)) }
        timeline.run(until: 6)
        #expect(found.value?.consoles.count == Detection.limit)
        #expect(found.value?.consoles.contains { $0.mac == Frames.ownMAC } == false)
        #expect(found.value?.consoles.first?.name == "PS5-123")
    }

    @Test func detectionSchedulesItsEarlyFinishOnce() {
        let timeline = VirtualTimeline()
        let transport = FakeTransport(timeline: timeline)
        let found = Box<Detection?>(nil)
        NetworkLocator(transport: transport, timeline: timeline).detect(on: [ControllerHarness.adapter], seconds: 60) { found.value = $0 }
        transport.capture(Self.answer(from: Frames.ps5MAC))
        transport.capture(Frames.search)
        let pending = timeline.pending
        for _ in 0..<50 { transport.capture(Frames.search) }
        #expect(timeline.pending == pending)
        timeline.run(until: 1)
        #expect(found.value?.consoles.count == 1 && found.value?.searchers.count == 1)
    }

    @Test func anotherDeviceAnsweringWithinTheWaitIsDetectedToo() {
        let timeline = VirtualTimeline()
        let transport = FakeTransport(timeline: timeline)
        let found = Box<Detection?>(nil)
        NetworkLocator(transport: transport, timeline: timeline).detect(on: [ControllerHarness.adapter], seconds: 60) { found.value = $0 }
        let second = Self.answer(from: MACAddress("78:c8:81:00:00:02")!), third = Self.answer(from: MACAddress("78:c8:81:00:00:03")!)
        transport.capture(Self.answer(from: Frames.ps5MAC))
        transport.capture(Frames.search)
        timeline.at(0.4) { transport.capture(second) }
        timeline.at(0.8) { transport.capture(third) }
        timeline.run(until: 1.2)
        #expect(found.value == nil)
        timeline.run(until: 1.4)
        #expect(found.value?.consoles.count == 3)
    }

    @Test func twoMakerAddressedSearchersWaitForDetect() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10")]
        seen.searchers = [.init(mac: MACAddress("c0:15:1b:00:00:03")!, ip: IPv4Address("192.0.2.20")!, interface: "en5"),
                          .init(mac: MACAddress("bc:60:a7:00:00:05")!, ip: IPv4Address("192.0.2.21")!, interface: "en5")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        #expect(h.saved == nil)
        #expect(h.controller.status(buildVersion: "41").setupProgress == "More than one device searched for a PS5. Choose your Portal with Detect in Settings.")
    }

    @Test func aMacOrAnotherRelaySearchingIsNeverTakenForThePortal() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10")]
        seen.searchers = [.init(mac: MACAddress("00:e0:4c:00:00:01")!, ip: IPv4Address("192.0.2.200")!, interface: "en5"),
                          .init(mac: MACAddress("5c:e9:1e:00:00:01")!, ip: IPv4Address("192.0.2.219")!, interface: "en5")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        #expect(h.saved == nil)
        #expect(h.controller.needsSetup)
        #expect(h.controller.status(buildVersion: "41").setupProgress == "Found PS5-123. Start a connection on your Portal to finish setup.")
    }

    @Test func savingDevicesWithTheBoostOffEndsSetup() throws {
        let h = try ControllerHarness(settings: nil)
        h.startAndSettle()
        var settings = ControllerHarness.settings
        settings.enabled = false
        #expect(h.controller.apply(settings) == nil)
        h.timeline.run(until: 2)
        #expect(!h.controller.needsSetup)
        #expect(h.controller.status(buildVersion: "41").needsSetup == false)
    }

    @Test func detectReportsWhatTheLocatorSaw() throws {
        let h = try ControllerHarness()
        var detection = Detection()
        detection.consoles = [Discovery.Console(mac: MACAddress("02:00:00:00:00:02")!, ip: IPv4Address("192.0.2.10")!, name: "PS5-123", type: "PS5")]
        h.locator.detection = detection
        let seen = Box<Detection?>(nil)
        h.controller.detect(seconds: 60) { seen.value = $0 }
        h.timeline.run(until: 2)
        #expect(seen.value == detection)
    }

    @Test func aFreshInstallWaitsForItsDevices() throws {
        let h = try ControllerHarness(settings: nil, adapters: [])
        h.startAndSettle()
        #expect(h.controller.state == .waiting)
        #expect(h.controller.needsSetup)
        #expect(h.controller.error == RelaySettings.setupMessage)
        #expect(h.controller.status(buildVersion: "12").needsSetup == true)
        #expect(h.transport.handles.isEmpty)
        #expect(h.lockText == nil)
        h.timeline.run(until: 120)
        #expect(h.transport.handles.isEmpty)
        #expect(h.controller.state == .waiting)
        var incomplete = ControllerHarness.settings
        incomplete.ps5MAC = ""
        #expect(h.controller.apply(incomplete) == "PS5 hardware address is not a hardware address like 00:11:22:33:44:55.")
        #expect(h.saved == nil)
        h.environment.adapters = [ControllerHarness.adapter]
        #expect(h.controller.apply(ControllerHarness.settings) == nil)
        h.timeline.run(until: 121.2)
        #expect(h.controller.state == .running)
        #expect(!h.controller.needsSetup)
    }

    @Test func keepAwakeIsSavedAndReportedWithoutARestart() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        #expect(h.controller.status(buildVersion: "47").keepAwake == false)
        let handles = h.transport.handles.count
        var next = h.controller.settings
        next.keepAwake = true
        #expect(h.controller.apply(next) == nil)
        h.timeline.run(until: 2)
        #expect(h.saved?.keepAwake == true)
        #expect(h.controller.settings.holdsMacAwake)
        #expect(h.controller.status(buildVersion: "47").keepAwake == true)
        #expect(h.transport.handles.count == handles)
        #expect(h.controller.state == .running)
    }

    @Test func invalidSettingsAreRefusedAndNothingChanges() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        var bad = h.controller.settings
        bad.ps5IP = "192.0.2.20"
        #expect(h.controller.apply(bad) == "The PS5 and Portal need different addresses.")
        #expect(h.controller.settings == ControllerHarness.settings)
        #expect(h.saved == nil)
        #expect(h.controller.state == .running)
    }

    @Test func turningOffStopsTheRelayAndReleasesTheLock() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        var off = h.controller.settings
        off.enabled = false
        #expect(h.controller.apply(off) == nil)
        h.timeline.run(until: 1.5)
        #expect(h.controller.state == .disabled)
        #expect(h.transport.allClosed)
        #expect(h.lockText == nil)
        #expect(h.saved?.enabled == false)
        #expect(h.controller.status(buildVersion: "12").error == nil)
        #expect(h.controller.apply(ControllerHarness.settings) == nil)
        h.timeline.run(until: 2.2)
        #expect(h.controller.state == .running)
        #expect(h.lockText == "\(getpid())")
    }

    @Test func turningOnWhenOffStartsOnceNotTwice() throws {
        let h = try ControllerHarness(settings: { var off = ControllerHarness.settings; off.enabled = false; return off }())
        h.startAndSettle()
        #expect(h.controller.state == .disabled)
        #expect(h.transport.handles.isEmpty)
        #expect(h.controller.apply(ControllerHarness.settings) == nil)
        h.timeline.run(until: 1.0)
        #expect(h.controller.state == .running)
        #expect(h.transport.handles.count == 2)
    }

    @Test func optionsApplyLiveAndAddressesRestart() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        var changed = h.controller.settings
        changed.profile = .mbps200
        changed.confirm = true
        #expect(h.controller.apply(changed) == nil)
        h.timeline.run(until: 1.0)
        #expect(h.controller.state == .running)
        #expect(h.transport.handles.count == 2)
        changed.portalIP = "192.0.2.21"
        #expect(h.controller.apply(changed) == nil)
        h.timeline.run(until: 2.0)
        #expect(h.transport.handles.count == 2)
        changed.portalMAC = "02:00:00:00:00:13"
        #expect(h.controller.apply(changed) == nil)
        h.timeline.run(until: 3.0)
        #expect(h.controller.state == .running)
        #expect(h.transport.handles.count == 4)
        #expect(h.kind.ps5Repairs.count >= 6)
        #expect(h.saved?.profile == .mbps200)
    }

    @Test func overlappingRestartsStartOneEngine() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.locator.delay = 3
        var changed = h.controller.settings
        changed.portalMAC = "02:00:00:00:00:13"
        #expect(h.controller.apply(changed) == nil)
        h.timeline.run(until: 1.5)
        changed.portalMAC = "02:00:00:00:00:14"
        #expect(h.controller.apply(changed) == nil)
        h.timeline.run(until: 30)
        let open = h.transport.handles.filter { !$0.closed && $0.filter.hasPrefix("(ether src") }
        #expect(open.count == 1)
        #expect(h.controller.state == .running)
    }

    @Test func aBetterConnectionThatDoesntReachThePS5IsNeverSwitchedTo() throws {
        let h = try ControllerHarness(adapters: [])
        h.environment.wifi = Self.wifi
        h.startAndSettle()
        let elsewhere = WiredAdapter(name: "en5", displayName: "USB LAN", mac: ControllerHarness.adapterMAC,
                                     addresses: [InterfaceAddress(address: IPv4Address("198.51.100.5")!, netmask: IPv4Address("255.255.255.0")!)])
        h.environment.adapters = [elsewhere]
        h.locator.answers["en5"] = Located()
        let handles = h.transport.handles.count
        h.timeline.run(until: 700)
        #expect(h.controller.onWiFi)
        #expect(h.locator.asked.filter { $0 == "en5" }.count >= 1)
        #expect(h.transport.handles.filter { $0.filter.hasPrefix("(ether src") }.count == 1)
        _ = handles
        #expect(!h.logs.contains { $0.contains("Moving the relay") })
    }

    @Test func aFailureIsRetriedWithALongerPauseEachTime() throws {
        let h = try ControllerHarness()
        h.transport.openErrors["ether src"] = TransportError("Permission denied")
        h.startAndSettle()
        #expect(h.controller.state == .error)
        #expect(h.controller.error == "Could not capture on en5: Permission denied")
        h.timeline.run(until: 4.9)
        #expect(h.controller.state == .error)
        h.timeline.run(until: 5.5)
        #expect(h.controller.state == .error)
        h.timeline.run(until: 14.9)
        #expect(h.controller.state == .error)
        h.transport.openErrors = [:]
        h.timeline.run(until: 15.5)
        #expect(h.controller.state == .running)
        #expect(h.controller.error == nil)
    }

    @Test func theRelayStepsAsideWhenTheOldServiceIsStartedByHand() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.timeline.at(1.0) { h.transport.capture(Frames.search) }
        h.timeline.at(1.5) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 2.0)
        #expect(h.controller.snapshot.inPath)
        h.loadOldService()
        h.timeline.run(until: 31.5)
        #expect(h.controller.state == .disabled)
        #expect(h.controller.error == "The old service was started, so the built-in relay turned itself off. Choose a bitrate to switch back.")
        #expect(h.transport.allClosed)
        #expect(h.lockText == nil)
        #expect(h.saved?.enabled == false)
        #expect(h.controller.status(buildVersion: "12").legacyServiceLoaded)
        #expect(h.kind.ps5Repairs.count >= 3 + 5 + 3)
        #expect(h.controller.apply(ControllerHarness.settings) == nil)
        h.timeline.run(until: 32.5)
        #expect(h.controller.state == .running)
        #expect(h.launchd.disabled.contains(PortalBitrate.legacyLabel))
    }

    @Test func aLockHeldByALiveRelayIsRespected() throws {
        let h = try ControllerHarness()
        try Data("1\n".utf8).write(to: URL(fileURLWithPath: h.lockPath))
        h.startAndSettle()
        #expect(h.controller.state == .error)
        #expect(h.controller.error == "Another relay is already running (process 1). Stop it before turning this one on.")
        #expect(h.transport.handles.isEmpty)
        #expect(h.lockText == "1\n")
    }

    @Test func aLockLeftByADeadRelayIsRemoved() throws {
        let h = try ControllerHarness()
        try Data("4194304\n".utf8).write(to: URL(fileURLWithPath: h.lockPath))
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.lockText == "\(getpid())")
    }

    @Test func aLockWhoseNumberNowBelongsToALaterProcessIsRemoved() throws {
        let h = try ControllerHarness()
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["60"]
        try other.run()
        defer { other.terminate() }
        try Data("\(other.processIdentifier)".utf8).write(to: URL(fileURLWithPath: h.lockPath))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: h.lockPath)
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.lockText == "\(getpid())")
    }

    @Test func stoppingForExitRepairsAndReleasesTheLock() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        let exited = Box(false)
        h.controller.stopForExit { exited.value = true }
        h.timeline.run(until: 1.5)
        #expect(exited.value)
        #expect(h.transport.allClosed)
        #expect(h.lockText == nil)
        #expect(h.kind.portalRepairs.count == 3 + 5)
        h.timeline.run(until: 40)
        #expect(h.transport.handles.count == 2)
    }

    enum Leaving: CaseIterable { case exit, sleep }

    /// Leaves at once and returns when that was allowed.
    func leave(_ how: Leaving, _ h: ControllerHarness) -> Box<TimeInterval?> {
        let left = Box<TimeInterval?>(nil)
        let timeline = h.timeline
        switch how {
        case .exit: h.controller.stopForExit { left.value = timeline.time }
        case .sleep: h.controller.prepareForSleep { left.value = timeline.time }
        }
        return left
    }

    static var off: RelaySettings {
        var off = ControllerHarness.settings
        off.enabled = false
        return off
    }

    func startAndStepIn(_ h: ControllerHarness) {
        h.startAndSettle()
        h.transport.capture(Frames.search)
        h.timeline.run(until: 1)
        #expect(h.controller.snapshot.inPath)
    }

    @Test(arguments: Leaving.allCases)
    func leavingDuringAStopWaitsForItsLastRepair(how: Leaving) throws {
        let h = try ControllerHarness()
        startAndStepIn(h)
        #expect(h.controller.apply(Self.off) == nil)
        h.timeline.run(until: 1.1)
        let left = leave(how, h)
        h.timeline.run(until: 5)
        #expect((left.value ?? 0) >= 2.5)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 1) == [10, 11, 12, 13, 14, 22, 25])
        #expect(h.transport.allClosed)
        #expect(h.lockText == nil)
    }

    @Test(arguments: Leaving.allCases)
    func leavingAfterAFailureWaitsForItsLastRepair(how: Leaving) throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.transport.capture(Frames.search)
        h.timeline.run(until: 0.7)
        let stranger = MACAddress("02:00:00:00:00:77")!
        h.transport.capture(Frames.arpReply(from: stranger, address: Frames.ps5IP, to: Frames.ownMAC), handle: 1)
        #expect(h.controller.state == .error)
        #expect(!h.controller.snapshot.inPath)
        h.timeline.run(until: 0.8)
        let left = leave(how, h)
        h.timeline.run(until: 20)
        #expect((left.value ?? 0) >= 2.2)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 0.8) == [19, 22])
        #expect(h.lockText == nil)
        #expect(h.transport.handles.count == 2)
    }

    @Test func turningOffTwiceKeepsTheLastRepairs() throws {
        let h = try ControllerHarness()
        startAndStepIn(h)
        #expect(h.controller.apply(Self.off) == nil)
        h.timeline.run(until: 1.1)
        #expect(h.controller.apply(Self.off) == nil)
        h.timeline.run(until: 2)
        #expect(h.lockText == "\(getpid())")
        h.timeline.run(until: 4)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 1) == [10, 11, 12, 13, 14, 22, 25])
        #expect(h.controller.state == .disabled)
        #expect(h.lockText == nil)
        #expect(h.logs.filter { $0 == "Boost off." }.count == 1)
    }

    @Test(arguments: [(1, "02:00:00:00:00:03"), (2, "02:00:00:00:00:03"), (1, "02:00:00:00:00:13")])
    func turningBackOnDuringTheStopStartsOneEngineAfterIt(offs: Int, portalMAC: String) throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        for _ in 0..<offs { #expect(h.controller.apply(Self.off) == nil) }
        h.timeline.run(until: 0.7)
        var on = ControllerHarness.settings
        on.portalMAC = portalMAC
        #expect(h.controller.apply(on) == nil)
        #expect(h.transport.handles.count == 2)
        h.timeline.run(until: 5)
        #expect(h.controller.state == .running)
        #expect(h.saved?.enabled == true)
        #expect(h.lockText == "\(getpid())")
        let open = h.transport.handles.filter { !$0.closed && $0.filter.hasPrefix("(ether src") }
        #expect(open.count == 1)
        #expect(open.first?.filter.contains(portalMAC) == true)
    }

    @Test func turningOffInThePathReportsTheRelayOutOfIt() throws {
        let h = try ControllerHarness()
        startAndStepIn(h)
        #expect(h.controller.apply(Self.off) == nil)
        h.timeline.run(until: 4)
        let status = h.controller.status(buildVersion: "12")
        #expect(status.state == .disabled && !status.inPath)
        #expect(status.counts.searches == 1)
    }

    @Test func afterSleepingInThePathTheAddressWatchWorksAgain() throws {
        let h = try ControllerHarness()
        startAndStepIn(h)
        h.controller.prepareForSleep {}
        h.timeline.run(until: 4)
        h.controller.wake()
        h.timeline.run(until: 5)
        #expect(h.controller.state == .running)
        #expect(!h.controller.snapshot.inPath)
        var changed = ControllerHarness.adapter
        changed.mac = MACAddress("02:00:00:00:00:0a")!
        h.environment.adapters = [changed]
        h.timeline.run(until: 12)
        #expect(h.controller.relayMAC == changed.mac)
        #expect(h.controller.state == .running)
    }

    @Test func sleepCancelsAStartUnderWayUntilWake() throws {
        let h = try ControllerHarness()
        h.locator.delay = 3
        h.controller.start()
        h.timeline.run(until: 1)
        let left = leave(.sleep, h)
        #expect(left.value == 1)
        h.timeline.run(until: 10)
        #expect(h.controller.state != .running)
        #expect(h.transport.handles.isEmpty)
        h.controller.wake()
        h.timeline.run(until: 20)
        #expect(h.controller.state == .running)
    }

    @Test func settingsAppliedDuringSleepWaitForWake() throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        _ = leave(.sleep, h)
        h.timeline.run(until: 4)
        var next = ControllerHarness.settings
        next.portalMAC = "02:00:00:00:00:13"
        #expect(h.controller.apply(next) == nil)
        h.timeline.run(until: 8)
        #expect(h.transport.allClosed)
        h.controller.wake()
        h.timeline.run(until: 9)
        #expect(h.controller.state == .running)
        #expect(h.controller.settings.portalMAC == next.portalMAC)
    }

    @Test func wakingBeforeTheStopEndsStartsAgain() throws {
        let h = try ControllerHarness()
        startAndStepIn(h)
        _ = leave(.sleep, h)
        h.timeline.run(until: 1.5)
        h.controller.wake()
        h.timeline.run(until: 5)
        #expect(h.controller.state == .running)
        #expect(h.lockText == "\(getpid())")
    }

    @Test(arguments: [false, true])
    func aChoiceMadeWhileSteppingAsideForTheOldServiceWins(offFirst: Bool) throws {
        let h = try ControllerHarness()
        h.startAndSettle()
        h.timeline.at(20) { h.transport.capture(Frames.search) }
        h.timeline.at(21) { h.transport.capture(Frames.startup) }
        h.timeline.at(25) { h.loadOldService() }
        h.timeline.run(until: 30.5)
        #expect(h.controller.state == .waiting)
        #expect(h.saved?.enabled == false)
        h.locator.delay = 3
        if offFirst { #expect(h.controller.apply(Self.off) == nil) }
        #expect(h.controller.apply(ControllerHarness.settings) == nil)
        h.timeline.run(until: 40)
        #expect(h.controller.state == .running)
        #expect(h.controller.settings.enabled && h.saved?.enabled == true)
        #expect(h.launchd.disabled.contains(PortalBitrate.legacyLabel))
        #expect(h.transport.handles.filter { !$0.closed && $0.filter.hasPrefix("(ether src") }.count == 1)
    }

    @Test func anExitDuringTheSwitchOverKeepsTheImportedSettings() throws {
        let h = try ControllerHarness(settings: nil, oldServiceInstalled: true)
        h.loadOldService()
        h.controller.start()
        h.timeline.run(until: 0.05)
        // Runs after the old service is retired and before the relay takes over.
        h.timeline.schedule(after: 0.05) { h.controller.stopForExit {} }
        h.timeline.run(until: 1)
        #expect(h.launchd.loaded.isEmpty)
        #expect(h.transport.handles.isEmpty)
        #expect(h.saved?.ps5MAC == "02:00:00:00:00:02")
        #expect(h.saved?.profile == .mbps200)
    }

    @Test(arguments: [
        (Located(ps5: IPv4Address("192.0.2.20")!), "192.0.2.20"),
        (Located(ps5: .unspecified), "192.0.2.10"),
        (Located(ps5: IPv4Address("192.0.2.200")!), "192.0.2.10"),
        (Located(ps5: IPv4Address("192.0.2.10")!, portal: .unspecified), "192.0.2.10"),
        (Located(ps5: IPv4Address("192.0.2.10")!, portal: IPv4Address("192.0.2.10")!), "192.0.2.10"),
    ])
    func onlyUsableAddressesAreLearned(answer: Located, ps5IP: String) throws {
        let h = try ControllerHarness()
        h.locator.answers["en5"] = answer
        h.startAndSettle()
        #expect(h.controller.state == .running)
        #expect(h.controller.settings.problem == nil)
        #expect(h.controller.settings.ps5IP == ps5IP)
        let network = h.controller.status(buildVersion: "12").network
        #expect(network?.ps5IP == ps5IP && network?.portalIP == "0.0.0.0")
        #expect(h.saved == nil || h.saved == h.controller.settings)
        h.controller.prepareForSleep {}
        h.timeline.run(until: 3)
        h.controller.wake()
        h.timeline.run(until: 4)
        #expect(h.controller.state == .running)
    }

    @Test func savedAddressesThatCannotBeRightAreDropped() throws {
        var saved = ControllerHarness.settings
        saved.portalIP = saved.ps5IP
        let h = try ControllerHarness(settings: saved)
        #expect(h.controller.settings.problem == nil)
        #expect(h.controller.settings.ps5IP == "192.0.2.10")
        h.startAndSettle()
        #expect(h.controller.state == .running)
        saved.ps5IP = "0.0.0.0"
        saved.portalIP = "192.0.2.20"
        #expect(saved.withoutUnusableAddresses.ps5IP == "")
        #expect(saved.withoutUnusableAddresses.portalIP == "192.0.2.20")
        #expect(ControllerHarness.settings.withoutUnusableAddresses == ControllerHarness.settings)
    }

    @Test func theLocatorIgnoresAddressesTheDevicesCannotHave() {
        let timeline = VirtualTimeline()
        let transport = FakeTransport(timeline: timeline)
        let found = Box<Located?>(nil)
        NetworkLocator(transport: transport, timeline: timeline)
            .locate(ps5: Frames.ps5MAC, portal: Frames.portalMAC, on: ControllerHarness.adapter, hints: []) { found.value = $0 }
        for address in [IPv4Address.unspecified, IPv4Address("198.51.100.7")!, IPv4Address("192.0.2.200")!, Frames.ps5IP] {
            transport.capture(Frames.arpReply(from: Frames.ps5MAC, address: address, to: Frames.ownMAC))
        }
        transport.capture(Frames.arpReply(from: Frames.portalMAC, address: .unspecified, to: Frames.ownMAC))
        timeline.run(until: 2)
        #expect(found.value == Located(ps5: Frames.ps5IP))
    }

    @Test func theSubnetsOwnAndBroadcastAddressesBelongToNoDevice() {
        func adapter(_ address: String, _ netmask: String) -> WiredAdapter {
            WiredAdapter(name: "en5", displayName: "USB LAN", mac: ControllerHarness.adapterMAC,
                         addresses: [InterfaceAddress(address: IPv4Address(address)!, netmask: IPv4Address(netmask)!)])
        }
        func usable(_ ip: String, _ adapter: WiredAdapter) -> Bool { adapter.canReachDevice(at: IPv4Address(ip)!) }
        let home = adapter("192.0.2.200", "255.255.255.0")
        #expect(!usable("192.0.2.0", home) && !usable("192.0.2.255", home))
        #expect(usable("192.0.2.1", home) && usable("192.0.2.254", home))
        let wide = adapter("172.16.1.200", "255.255.254.0")
        #expect(usable("172.16.0.255", wide) && usable("172.16.1.0", wide) && !usable("172.16.1.255", wide))
        #expect(usable("192.0.2.1", adapter("192.0.2.0", "255.255.255.254")))
    }

    @Test func setupLooksAgainWhenTheDevicesItFoundCannotBeSaved() throws {
        let h = try ControllerHarness(settings: nil)
        var seen = Detection()
        seen.consoles = [Self.console("78:c8:81:00:00:02", "192.0.2.10")]
        seen.searchers = [.init(mac: MACAddress("c0:15:1b:00:00:03")!, ip: IPv4Address("192.0.2.10")!, interface: "en5")]
        h.locator.detection = seen
        h.startAndSettle()
        h.timeline.run(until: 3)
        #expect(h.saved == nil && h.controller.needsSetup)
        seen.searchers = [.init(mac: MACAddress("c0:15:1b:00:00:03")!, ip: IPv4Address("192.0.2.20")!, interface: "en5")]
        h.locator.detection = seen
        h.timeline.run(until: 20)
        #expect(h.saved?.portalIP == "192.0.2.20")
        #expect(!h.controller.needsSetup)
    }

    @Test func settingsStoreRoundTripsPrivately() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString).appendingPathComponent("a/settings.json")
        let store = SettingsStore(url: url)
        #expect(store.load() == nil)
        let settings = ControllerHarness.settings
        try store.save(settings)
        #expect(store.load() == settings)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((folder[.posixPermissions] as? Int) == 0o700)
    }

    @Test func theMacReportsItsWiredAdaptersWithoutWiFi() {
        let environment = SystemConfigurationEnvironment()
        let adapters = environment.wiredAdapters()
        #expect(!adapters.isEmpty)
        #expect(adapters.allSatisfy { $0.mac != MACAddress("02:00:00:00:00:00")! })
        #expect(!adapters.contains { $0.displayName == "Wi-Fi" })
        // Wi-Fi is en0 only on Macs without built-in Ethernet.
        if let wifi = environment.wifiAdapter() { #expect(!adapters.contains { $0.name == wifi.name }) }
    }

    @Test func wiFiReportsTheAddressItIsUsingNow() throws {
        guard let wifi = SystemConfigurationEnvironment().wifiAdapter() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = [wifi.name]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text.contains("ether \(wifi.mac)"))
        #expect(!wifi.addresses.isEmpty)
    }

    @Test func launchdReadsTheRealSystemDomain() throws {
        let launchd = ProcessLaunchd()
        #expect(!launchd.isLoaded("com.oliverames.no.such.service"))
        #expect(!launchd.isDisabled("com.oliverames.no.such.service"))
    }
}

extension ControllerHarness {
    var kind: FakeTransport.Kind { transport.kinds }
}
