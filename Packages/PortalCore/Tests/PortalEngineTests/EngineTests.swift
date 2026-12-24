import Foundation
import Testing
import PortalCore
import PortalEngine
import CryptoKit

final class Harness: @unchecked Sendable {
    let timeline = VirtualTimeline()
    let transport: FakeTransport
    private(set) var logs: [String] = []
    private(set) var snapshots: [RelayEngine.Snapshot] = []
    private(set) var failures: [String] = []
    private(set) var healthChecks = 0
    private(set) var silences: [String] = []
    var healthProblem: String?
    var stopped = false
    var engine: RelayEngine!

    init(profile: BitrateProfile = .mbps100, confirm: Bool = true, timing: RelayEngine.Timing = RelayEngine.Timing(), autoStart: Bool = true) {
        transport = FakeTransport(timeline: timeline)
        engine = RelayEngine(
            profile: profile, confirm: confirm, state: Frames.state, ownIP: nil, transport: transport, timeline: timeline,
            events: .init(
                log: { [weak self] text in self?.logs.append(text) },
                changed: { [weak self] snapshot in self?.snapshots.append(snapshot) },
                failed: { [weak self] reason in self?.failures.append(reason) },
                checkHealth: { [weak self] in
                    self?.healthChecks += 1
                    return self?.healthProblem
                },
                ps5StoppedAnswering: { [weak self] reason in self?.silences.append(reason) }),
            timing: timing)
        if autoStart { engine.start() }
    }

    var kind: FakeTransport.Kind { transport.kinds }
    var last: RelayEngine.Snapshot { engine.snapshot }
    var mainHandle: FakeTransport.Handle { transport.handles[0] }
    var allClosed: Bool { transport.handles.allSatisfy(\.closed) }

    func requestedBitrate(index: Int = 0) throws -> String {
        let fixture = Frames.fixture()
        let payload = Frames.payload(of: transport.kinds.toPS5[index].frame)
        let cipher = try StartupEdit.decodeBase64(Array(payload[fixture.position..<fixture.position + 800]))
        let plain = zip(cipher, fixture.stream).map(^)
        return String(decoding: plain[334..<339], as: UTF8.self)
    }

    func stopAndRun(until end: TimeInterval) {
        engine.stop { [weak self] in self?.stopped = true }
        timeline.run(until: end)
    }
}

func tenthsofaSecond(_ times: [TimeInterval], from start: TimeInterval = 0) -> [Int] {
    times.filter { $0 >= start }.map { Int(($0 * 10).rounded()) }
}

@Suite struct EngineTests {
    @Test func aDeadCaptureFailsTheEngineAndRepairs() {
        let h = Harness()
        h.timeline.run(until: 0.5)
        let repairsBefore = h.kind.portalRepairs.count
        h.transport.breakCapture()
        #expect(h.failures.count == 1)
        #expect(h.failures.first?.contains("stopped: device not configured") == true)
        #expect(h.kind.portalRepairs.count > repairsBefore)
        #expect(h.allClosed)
    }

    @Test func theRelaysOwnRedirectsAreNotAnAddressConflict() {
        let h = Harness()
        h.transport.capture(Arp.toPortal(Frames.state, repair: false), handle: 1)
        h.transport.capture(Arp.toPS5(Frames.state, repair: false), handle: 1)
        h.timeline.run(until: 0.5)
        #expect(h.failures.isEmpty)
    }

    @Test func theTestPacketIsUpstreams() {
        let digest = SHA256.hash(data: Data(Frames.fixture().packet)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "9d066d0b328069cecea868409a2a6c8694714576d890c46922885df88df6be04")
    }

    @Test func confirmationOffEditsTheRequestAndLeavesAfterTheHold() {
        var timing = RelayEngine.Timing()
        timing.step.hold = 1.0
        let h = Harness(confirm: false, timing: timing)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.2) { h.transport.capture(Frames.startup) }
        h.timeline.at(1.6) { h.transport.capture(Frames.button) }
        h.timeline.run(until: 4.0)
        #expect(h.last.counts.editedRequests == 1)
        #expect((h.kind.portalRedirects.max() ?? 0) <= 1.2 + timing.step.hold + 0.15)
        #expect(h.kind.ps5Redirects.isEmpty)
        #expect(h.kind.ps5Repairs.filter { $0 < 0.5 }.count >= 3)
        #expect(h.failures.isEmpty)
    }

    @Test func confirmationOnReadsThreeTargetsAndLeaves() throws {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.at(1.3) { h.transport.capture(Frames.report(97_087_000)) }
        h.timeline.at(1.6) { h.transport.capture(Frames.button) }
        h.timeline.at(1.8) { h.transport.capture(Frames.report(97_100_000)) }
        h.timeline.at(2.1) { h.transport.capture(Frames.report(97_080_000)) }
        h.timeline.run(until: 5.0)
        let kind = h.kind
        #expect((kind.ps5Redirects.min() ?? .infinity) >= 1.0)
        #expect(kind.toPortal.count == 3)
        #expect(h.last.session.confirmedTargetMbps == 97.1)
        #expect(h.last.session.targets?.minMbps == 97.1 && h.last.session.targets?.maxMbps == 97.1 && h.last.session.targets?.reports == 3)
        #expect((kind.ps5Redirects.max() ?? .infinity) < 2.1 + 1.0)
        #expect(kind.ps5Repairs.contains { $0 > 2.1 })
        #expect(kind.portalRepairs.contains { $0 > 2.1 })
        #expect((h.last.session.relayDelay.input?.samples ?? 0) >= 2)
        let requested = try h.requestedBitrate()
        #expect(requested == "1e+05")
        #expect(h.logs.contains { $0.contains("PS5 confirmed: target 97.1 Mbps.") })
        #expect(h.logs.contains { $0.contains("Stepped out (PS5 confirmed)") })
        #expect(h.last.lastEdit != nil && h.last.lastRelease != nil)
        #expect(!h.last.inPath)
    }

    @Test func aLowTargetIsReportedAsNotAccepted() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        for (index, at) in [1.3, 1.8, 2.3].enumerated() {
            h.timeline.at(at) { h.transport.capture(Frames.report(36_000_000 + UInt64(index) * 1000)) }
        }
        h.timeline.run(until: 6.0)
        #expect(h.last.session.confirmedTargetMbps == 36.0)
        #expect(h.logs.contains { $0.contains("PS5 did not accept the boost: target 36.0 Mbps.") })
    }

    @Test func aSilentPS5MakesTheRelayLeaveAtTheLimit() {
        var timing = RelayEngine.Timing()
        timing.confirmLimit = 2.0
        let h = Harness(timing: timing)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 6.0)
        let kind = h.kind
        #expect((kind.ps5Redirects.max() ?? .infinity) <= 1.0 + 2.0 + 0.15)
        #expect(h.last.session.confirmedTargetMbps == nil)
        #expect(h.logs.contains { $0.contains("Stepped out (PS5 target not reported in time)") })
        #expect(tenthsofaSecond(kind.ps5Repairs, from: 2.95) == [30, 31, 33, 40, 60])
        #expect(tenthsofaSecond(kind.portalRepairs, from: 2.95) == [30, 31, 33, 40, 60])
    }

    @Test func aNewSearchDuringTheTwoWayWindowPutsThePS5BackOnTheDirectPath() {
        var timing = RelayEngine.Timing()
        timing.step.searchLimit = 2.0
        let h = Harness(timing: timing)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.at(1.5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 8.0)
        let kind = h.kind
        #expect((kind.ps5Redirects.max() ?? .infinity) < 1.6)
        #expect(tenthsofaSecond(kind.ps5Repairs, from: 1.5) == [15, 15, 16, 18, 25, 35, 36, 38, 45, 65])
        #expect((kind.portalRedirects.max() ?? 0) >= 3.4)
        #expect(h.logs.contains { $0.contains("Stepped out (no session started)") })
        #expect(tenthsofaSecond(kind.portalRepairs, from: 3.4) == [35, 36, 38, 45, 65])
    }

    @Test func aColdStartThatMissesTheRequestStepsOutAndWarns() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        for index in 0..<60 {
            h.timeline.at(0.8 + Double(index) * 0.01) { h.transport.capture(Frames.button) }
        }
        h.timeline.run(until: 6.0)
        let kind = h.kind
        #expect(h.last.counts.editedRequests == 0)
        #expect(h.last.counts.unmatchedSessions == 1)
        #expect(h.last.lastUnmatched != nil)
        #expect(h.last.missedBoost != nil)
        #expect(h.last.unmatchedSizes == Array(repeating: "controller input".utf8.count, count: 12))
        #expect(kind.portalRepairs.contains { $0 >= 1.19 && $0 < 1.24 })
        #expect((kind.portalRedirects.max() ?? .infinity) < 1.24)
        #expect(h.logs.contains { $0.contains("Stream started with no matching startup request") })
        #expect(h.logs.contains { $0.contains("Stepped out (stream started without a matching request)") })
    }

    @Test func anEditedConnectionLaterClearsTheWarning() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        for index in 0..<45 { h.timeline.at(0.8 + Double(index) * 0.01) { h.transport.capture(Frames.button) } }
        h.timeline.run(until: 1.5)
        #expect(h.last.missedBoost != nil)
        h.timeline.at(2.0) { h.transport.capture(Frames.search) }
        h.timeline.at(2.5) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 4.0)
        #expect(h.last.missedBoost == nil)
    }

    @Test func noSessionLeavesAfterTheLimit() {
        var timing = RelayEngine.Timing()
        timing.step.searchLimit = 2.0
        let h = Harness(timing: timing)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 8.0)
        #expect(h.last.counts.searches == 1)
        #expect(h.logs.contains { $0.contains("Stepped out (no session started)") })
        #expect(tenthsofaSecond(h.kind.portalRedirects, from: 2.45).isEmpty)
        #expect(h.kind.portalRedirects.last.map { abs($0 - 2.4) < 0.03 } == true)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 2.45) == [25, 26, 28, 35, 55])
        #expect(tenthsofaSecond(h.kind.ps5Repairs, from: 2.45) == [25, 26, 28, 35, 55])
    }

    func ps5Answers(_ h: Harness, at: TimeInterval) {
        h.timeline.at(at) {
            h.transport.capture(Frames.arpReply(from: Frames.ps5MAC, address: Frames.ps5IP, to: Frames.ownMAC),
                                handle: h.transport.handles.count - 1)
        }
    }

    @Test func aPS5ThatStopsAnsweringIsLookedForAgain() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 2.0
        let h = Harness(timing: timing)
        ps5Answers(h, at: 0.4)
        ps5Answers(h, at: 2.4)
        h.timeline.run(until: 5.0)
        #expect(h.silences.isEmpty)
        h.timeline.run(until: 9.5)
        #expect(h.silences == ["The PS5 stopped answering at 192.0.2.10. Looking for it again."])
        #expect(h.logs.contains("The PS5 stopped answering at 192.0.2.10. Looking for it again."))
        #expect(h.engine.running)
        h.timeline.run(until: 20)
        #expect(h.silences.count == 1)
    }

    @Test func aPS5ThatNeverAnsweredThisEngineIsLeftToTheConnectionCheck() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 2.0
        let h = Harness(timing: timing)
        h.timeline.run(until: 20)
        #expect(h.silences.isEmpty)
    }

    @Test func aSearchThatNeverReachesThePS5sAddressLooksForThePS5() {
        var timing = RelayEngine.Timing()
        timing.step.searchLimit = 2.0
        let h = Harness(timing: timing)
        h.timeline.at(5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 9)
        #expect(h.logs.contains { $0.contains("Stepped out (no session started)") })
        #expect(h.silences == ["The Portal searched but never connected through the PS5's address 192.0.2.10, which no longer answers. Looking for the PS5 again."])
    }

    @Test func aCancelledConnectionWithThePS5StillAnsweringChangesNothing() {
        var timing = RelayEngine.Timing()
        timing.step.searchLimit = 2.0
        let h = Harness(timing: timing)
        h.timeline.at(5) { h.transport.capture(Frames.search) }
        ps5Answers(h, at: 7.3)
        h.timeline.run(until: 12)
        #expect(h.logs.contains { $0.contains("Stepped out (no session started)") })
        #expect(h.silences.isEmpty)
    }

    @Test func aPortalSearchingFromANewAddressBeforeAnyEditStartsOverOnIt() throws {
        let h = Harness()
        let moved = IPv4Address("192.0.2.88")!
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.search(from: moved)) }
        h.timeline.run(until: 1.5)
        #expect(h.engine.state.portalIP == moved)
        #expect(h.logs.contains("Stepped out (the Portal searched again from a new address); starting over on it."))
        #expect(h.logs.contains("The Portal is at 192.0.2.88 now, not 192.0.2.20."))
        func target(_ frame: [UInt8]) -> IPv4Address? { IPv4Address(bytes: Array(frame[38..<42])) }
        let toPortal = h.transport.sent.filter { $0.frame.count >= 42 && $0.frame[0..<6].elementsEqual(Frames.portalMAC.bytes) && $0.frame[12] == 0x08 && $0.frame[13] == 0x06 }
        #expect(toPortal.contains { $0.at == 1.0 && Arp.addresses(in: $0.frame)?.senderMAC == Frames.ps5MAC && target($0.frame) == Frames.portalIP })
        #expect(toPortal.contains { $0.at > 1.0 && Arp.addresses(in: $0.frame)?.senderMAC == Frames.ownMAC && target($0.frame) == moved })
        #expect(!toPortal.contains { $0.at > 1.0 && Arp.addresses(in: $0.frame)?.senderMAC == Frames.ownMAC && target($0.frame) == Frames.portalIP })
        #expect(h.engine.snapshot.inPath)
        let startup = Frames.udp(source: Frames.portalMAC, destination: Frames.ownMAC, from: moved, to: Frames.ps5IP,
                                 sourcePort: 50000, destinationPort: 9296, payload: Frames.fixture().packet)
        h.transport.capture(startup, handle: h.transport.handles.count - 1)
        #expect(h.last.counts.editedRequests == 1)
    }

    @Test func aNewAddressAfterAnEditWaitsForTheSessionToEnd() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.at(1.5) { h.transport.capture(Frames.search(from: IPv4Address("192.0.2.88")!)) }
        h.timeline.run(until: 2.0)
        #expect(h.engine.state.portalIP == Frames.portalIP)
    }

    @Test func manyRequestsAtOnceShareOneLaterStatusUpdate() {
        let h = Harness()
        h.timeline.run(until: 0.5)
        h.transport.capture(Frames.search)
        let before = h.snapshots.count
        let startup = Frames.startup
        for _ in 0..<200 { h.transport.capture(startup) }
        #expect(h.kind.toPS5.count == 200)
        #expect(h.snapshots.count - before <= h.engine.timing.promptPublishes)
        #expect(h.logs.count <= h.engine.timing.packetLogLines + 5)
        h.timeline.run(until: 2)
        #expect(h.snapshots.last?.counts.editedRequests == 200)
        #expect(h.snapshots.count - before <= h.engine.timing.promptPublishes + 2)
    }

    @Test func aChangingPortalAddressIsFollowedOnlyAFewTimesAtOnce() {
        let h = Harness()
        h.timeline.run(until: 1.5)
        let moved = IPv4Address("192.0.2.88")!
        let handles = h.transport.handles.count, logs = h.logs.count, snapshots = h.snapshots.count
        func search(from ip: IPv4Address) {
            h.transport.capture(Frames.search(from: ip), handle: h.transport.handles.last { !$0.closed }!.index)
        }
        for index in 0..<100 { search(from: index % 2 == 0 ? moved : Frames.portalIP) }
        #expect(h.transport.handles.count - handles == h.engine.timing.addressChanges)
        #expect(h.logs.count - logs <= 12)
        #expect(h.snapshots.count - snapshots <= h.engine.timing.promptPublishes + 1)
        #expect(h.last.counts.searches == 100)
        #expect(h.engine.state.portalIP == moved)
        h.timeline.run(until: 12)
        search(from: Frames.portalIP)
        #expect(h.engine.state.portalIP == Frames.portalIP)
    }

    @Test func aRequestRepeatedForeverStillLetsTheRelayLeave() {
        let h = Harness()
        let startup = Frames.startup
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        for index in 0..<12 { h.timeline.at(1 + Double(index) * 10) { h.transport.capture(startup) } }
        h.timeline.run(until: 14)
        #expect(h.last.inPath)
        h.timeline.run(until: 45)
        #expect(!h.last.inPath)
        #expect(h.healthChecks > 0)
        h.timeline.run(until: 120)
        #expect(!h.last.inPath)
    }

    @Test func connectingAgainRightAfterEachReleaseLetsTheHealthCheckRun() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 5
        timing.step.hold = 2
        timing.step.pathLimit = 20
        timing.step.restAfterSearching = 5
        let h = Harness(confirm: false, timing: timing)
        let startup = Frames.startup
        for index in 0..<12 {
            h.timeline.at(0.5 + Double(index) * 2.04) {
                h.transport.capture(Frames.search)
                h.transport.capture(startup)
            }
        }
        h.timeline.run(until: 20.5)
        #expect(h.last.inPath)
        #expect(h.last.counts.editedRequests == 10)
        #expect(h.healthChecks == 0)
        h.timeline.run(until: 22.5)
        #expect(!h.last.inPath)
        #expect(h.healthChecks > 0)
    }

    @Test func enteringAndLeavingManyTimesAtOnceSharesOneLaterStatusUpdate() {
        let h = Harness()
        h.timeline.run(until: 0.4)
        let before = h.snapshots.count
        let search = Frames.search, button = Frames.button
        for index in 0..<33 {
            h.timeline.at(0.5 + Double(index) * 0.03) {
                h.transport.capture(search)
                for _ in 0..<h.engine.timing.unmatchedStream { h.transport.capture(button) }
            }
        }
        h.timeline.run(until: 1.49)
        #expect(h.kind.portalRepairs.filter { $0 >= 0.5 }.count >= 33)
        #expect(h.snapshots.dropFirst(before).prefix(3).map(\.inPath) == [true, true, false])
        #expect(h.snapshots.count - before <= h.engine.timing.pathPublishes + h.engine.timing.promptPublishes + 1)
        h.timeline.run(until: 3)
        #expect(h.snapshots.last?.inPath == false)
        #expect(h.snapshots.last?.counts.searches == 33)
        #expect(h.snapshots.last?.counts.unmatchedSessions == 33)
        #expect(h.snapshots.count - before <= h.engine.timing.pathPublishes + h.engine.timing.promptPublishes + 2)
    }

    @Test func aPortalStuckSearchingLetsTheHealthCheckRun() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 1.0
        timing.step.searchLimit = 2.0
        timing.step.searchingLimit = 5.0
        timing.step.restAfterSearching = 3.0
        let h = Harness(timing: timing)
        h.timeline.run(until: 0.2)
        let before = h.healthChecks
        for second in 1...12 { h.timeline.at(Double(second)) { h.transport.capture(Frames.search) } }
        h.timeline.run(until: 12.5)
        #expect(h.logs.contains { $0.contains("Stepped out (Portal kept searching without a session)") })
        #expect(h.healthChecks > before)
    }

    @Test func startupRepairsBothDevicesAndChecksAddresses() {
        let h = Harness()
        h.timeline.run(until: 1.5)
        #expect(h.transport.handles.count == 2)
        #expect(h.mainHandle.filter == CaptureFilter.main(Frames.state))
        #expect(h.transport.handles[1].filter == CaptureFilter.addressReplies(Frames.state))
        #expect(tenthsofaSecond(h.kind.portalRepairs) == [0, 1, 2, 12, 15])
        #expect(tenthsofaSecond(h.kind.ps5Repairs) == [0, 1, 2, 12, 15])
        let questions = h.transport.sent.filter { $0.handle == 1 && $0.frame.count > 21 && $0.frame[21] == 1 }
        #expect(questions.count == 8)
        #expect(tenthsofaSecond(questions.map(\.at)) == [0, 0, 3, 3, 6, 6, 9, 9])
        #expect(h.transport.handles[1].closed)
        #expect(!h.mainHandle.closed)
        #expect(h.logs.contains { $0.contains("Waiting for the Portal to start a connection (profile 100).") })
    }

    @Test func theDevicesThemselvesAnsweringForTheirAddressesChangeNothing() {
        let h = Harness()
        h.timeline.at(0.4) {
            h.transport.capture(Frames.arpReply(from: Frames.ps5MAC, address: Frames.ps5IP, to: Frames.ownMAC), handle: 1)
            h.transport.capture(Frames.arpReply(from: Frames.portalMAC, address: Frames.portalIP, to: Frames.ownMAC), handle: 1)
        }
        h.timeline.run(until: 1.5)
        #expect(h.failures.isEmpty)
        #expect(h.engine.running)
    }

    @Test func anotherDeviceOnThePortalsOldAddressIsForgottenNotFatal() {
        let h = Harness()
        let stranger = MACAddress("02:00:00:00:00:78")!
        h.timeline.at(0.4) { h.transport.capture(Frames.arpReply(from: stranger, address: Frames.portalIP, to: Frames.ownMAC), handle: 1) }
        h.timeline.run(until: 2.0)
        #expect(h.failures.isEmpty)
        #expect(h.engine.running)
        #expect(h.engine.state.portalIP.isUnspecified)
        let before = h.transport.sent.count
        h.timeline.run(until: 3.0)
        #expect(h.transport.sent.count == before)
        h.transport.capture(Frames.search(from: IPv4Address("192.0.2.88")!), handle: h.transport.handles.count - 1)
        #expect(h.engine.state.portalIP == IPv4Address("192.0.2.88")!)
    }

    @Test func anotherDeviceAnsweringForAnAddressStopsTheRelay() {
        let h = Harness()
        let stranger = MACAddress("02:00:00:00:00:77")!
        h.timeline.at(0.4) { h.transport.capture(Frames.arpReply(from: stranger, address: Frames.ps5IP, to: Frames.ownMAC), handle: 1) }
        h.timeline.run(until: 1.0)
        #expect(h.failures.count == 1)
        #expect(h.failures.first == "The PS5's address 192.0.2.10 now belongs to 02:00:00:00:00:77. Looking for the PS5 again.")
        #expect(!h.engine.running)
        #expect(h.allClosed)
        #expect(h.kind.ps5Repairs.count >= 3)
        #expect(h.kind.portalRepairs.count >= 3)
        #expect(h.logs.contains { $0.contains("ERROR: The PS5's address") })
    }

    @Test func theNetworkIsCheckedWhileTheRelayWaits() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 1.0
        let h = Harness(timing: timing)
        h.timeline.run(until: 3.5)
        #expect(h.healthChecks == 3)
        #expect(h.failures.isEmpty)
        h.healthProblem = "IPv4 forwarding is enabled."
        h.timeline.run(until: 4.5)
        #expect(h.failures == ["IPv4 forwarding is enabled."])
        #expect(!h.engine.running)
        #expect(h.allClosed)
    }

    @Test func aHealthProblemWaitsUntilTheRelayIsOutOfThePath() {
        var timing = RelayEngine.Timing()
        timing.healthEvery = 1.0
        let h = Harness(timing: timing)
        h.timeline.at(0.2) { h.healthProblem = "IPv4 forwarding is enabled." }
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 15.5)
        #expect(h.healthChecks == 0)
        #expect(h.failures.isEmpty)
        h.timeline.run(until: 18.0)
        #expect(h.failures == ["IPv4 forwarding is enabled."])
        #expect(!h.engine.running)
        h.timeline.run(until: 20.0)
        #expect(h.allClosed)
    }

    @Test func stoppingRepairsBothDevicesAndClosesTheCapture() {
        let h = Harness()
        h.timeline.run(until: 0.5)
        h.stopAndRun(until: 1.5)
        #expect(h.kind.ps5Repairs.filter { $0 >= 0.5 }.map { ($0 * 20).rounded() } == [10, 11, 12])
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 0.5) == [5, 6, 7, 8, 9])
        #expect(h.stopped)
        #expect(h.allClosed)
        h.transport.capture(Frames.search)
        h.transport.capture(Frames.startup)
        h.timeline.run(until: 2.0)
        #expect(h.kind.portalRedirects.isEmpty)
        #expect(h.kind.toPS5.isEmpty)
    }

    @Test func aCaptureFailureIsReported() {
        let h = Harness(autoStart: false)
        h.transport.openErrors["ether src"] = TransportError("Permission denied")
        h.engine.start()
        #expect(h.failures == ["Could not capture on en0: Permission denied"])
        #expect(h.transport.sent.isEmpty)
        #expect(!h.engine.running)
    }

    @Test func aSendFailureStopsTheRelay() {
        let h = Harness()
        h.timeline.run(until: 0.5)
        h.transport.sendError = TransportError("Device not configured")
        h.timeline.at(0.6) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 1.0)
        #expect(h.failures == ["Could not send: Device not configured"])
        #expect(!h.logs.contains { $0.contains("Stepped out") })
        #expect(!h.engine.running)
        h.timeline.run(until: 2.5)
        #expect(h.allClosed)
    }

    @Test func optionsApplyWithoutARestart() throws {
        let h = Harness()
        h.engine.apply(profile: .mbps65, confirm: false)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 2.0)
        let first = try h.requestedBitrate()
        #expect(first == "65000")
        #expect(h.kind.ps5Redirects.isEmpty)
        h.engine.apply(profile: .mbps200, confirm: true)
        h.timeline.at(3.0) { h.transport.capture(Frames.search) }
        h.timeline.at(3.5) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 4.0)
        let second = try h.requestedBitrate(index: 1)
        #expect(second == "2e+05")
        #expect(h.kind.ps5Redirects.contains { $0 >= 3.5 })
    }

    @Test func forwardingDelaysComeFromTheCaptureTimestamp() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.at(1.1) { h.transport.capture(Frames.button, capturedAgo: 0.004) }
        h.timeline.at(1.2) { h.transport.capture(Frames.button, capturedAgo: 0.002) }
        h.timeline.run(until: 1.25)
        #expect(h.last.session.relayDelay.input?.samples == 1)
        h.timeline.at(2.1) { h.transport.capture(Frames.button) }
        h.timeline.run(until: 2.15)
        let input = h.last.session.relayDelay.input
        #expect(input?.samples == 4)
        #expect(abs((input?.medianMs ?? 0) - 1.0) < 0.01)
        #expect(abs((input?.maxMs ?? 0) - 4.0) < 0.01)
    }
}

func startup(fieldSize: Int) -> [UInt8] {
    var frame = Frames.startup
    let at = 42 + 45
    precondition(frame[at - 1] == 0x1a && frame[at] == 0xf8 && frame[at + 1] == 0x11)
    frame[at] = UInt8(fieldSize & 0x7f) | 0x80
    frame[at + 1] = UInt8(fieldSize >> 7)
    return frame
}

@Suite struct LateRepairAndProfileTests {
    @Test func stoppingRightAfterARedirectRepairsAgainAndKeepsForwarding() throws {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 1.7)
        let toPortalBefore = h.kind.toPortal.count, toPS5Before = h.kind.toPS5.count
        h.engine.stop { h.stopped = true }
        h.timeline.at(1.9) { h.transport.capture(Frames.report(97_000_000)) }
        h.timeline.at(2.0) { h.transport.capture(Frames.button) }
        h.timeline.run(until: 2.3)
        #expect(!h.stopped)
        #expect(h.kind.toPortal.count == toPortalBefore + 1)
        #expect(h.kind.toPS5.count == toPS5Before + 1)
        h.timeline.run(until: 3.5)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 1.7) == [17, 18, 19, 20, 21, 29, 32])
        #expect(tenthsofaSecond(h.kind.ps5Repairs, from: 1.7).suffix(2) == [29, 32])
        #expect(h.stopped)
        #expect(h.allClosed)
        #expect(h.kind.portalRedirects.filter { $0 > 1.71 } == [])
        #expect(h.logs.contains { $0.contains("Forwarded 2 frames while repairing.") })
        h.transport.capture(Frames.button)
        #expect(h.kind.toPS5.count == toPS5Before + 1)
    }

    @Test func aSecondStopWaitsForTheRepairsOfTheFirst() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 1.0)
        let second = Box(false)
        h.engine.stop { h.stopped = true }
        h.timeline.run(until: 1.1)
        h.engine.stop { second.value = true }
        h.engine = nil
        h.timeline.run(until: 2.45)
        #expect(!h.stopped && !second.value)
        h.timeline.run(until: 3.0)
        #expect(h.stopped && second.value)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 1.0) == [10, 11, 12, 13, 14, 22, 25])
        #expect(h.allClosed)
    }

    @Test func aCaptureErrorDuringAStopIsNotANewFailure() {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 1.0)
        h.engine.stop { h.stopped = true }
        h.timeline.run(until: 1.1)
        h.transport.breakCapture()
        h.transport.breakCapture()
        #expect(h.failures.isEmpty)
        #expect(h.logs.filter { $0.contains("stopped: device not configured") }.count == 1)
        #expect(!h.stopped)
        h.timeline.run(until: 3.0)
        #expect(h.stopped)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 1.0) == [10, 11, 12, 13, 14, 22, 25])
    }

    @Test(arguments: [true, false])
    func leavingThePathIsPublished(byFailing: Bool) {
        let h = Harness()
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.run(until: 1.0)
        #expect(h.snapshots.last?.inPath == true)
        if byFailing { h.transport.breakCapture() } else { h.engine.stop {} }
        #expect(h.snapshots.last?.inPath == false)
        #expect(h.snapshots.last?.counts.searches == 1)
        #expect(h.snapshots.last?.lastRelease != nil)
    }

    @Test func failingRightAfterARedirectRepairsAgain() {
        let h = Harness()
        let stranger = MACAddress("02:00:00:00:00:77")!
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(0.7) { h.transport.capture(Frames.arpReply(from: stranger, address: Frames.ps5IP, to: Frames.ownMAC), handle: 1) }
        h.timeline.run(until: 1.0)
        #expect(h.failures.count == 1)
        #expect(!h.mainHandle.closed)
        h.transport.capture(Frames.button)
        #expect(h.kind.toPS5.count == 1)
        h.timeline.run(until: 3.0)
        #expect(tenthsofaSecond(h.kind.portalRepairs, from: 0.7) == [7, 7, 7, 19, 22])
        #expect(tenthsofaSecond(h.kind.ps5Repairs, from: 0.7) == [7, 7, 7, 19, 22])
        #expect(h.allClosed)
    }

    @Test(arguments: [(BitrateProfile.mbps35, "35000"), (.mbps45, "45000"), (.mbps55, "55000"), (.mbps65, "65000")])
    func lowerProfilesChangeTheLeadingDigit(profile: BitrateProfile, expected: String) throws {
        let h = Harness(profile: profile, confirm: false)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        h.timeline.run(until: 2.0)
        #expect(try h.requestedBitrate() == expected)
    }

    @Test func aLowProfileCountsAsAcceptedNearItsOwnRate() {
        let h = Harness(profile: .mbps35)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        for (index, at) in [1.3, 1.8, 2.3].enumerated() {
            h.timeline.at(at) { h.transport.capture(Frames.report(33_000_000 + UInt64(index) * 1000)) }
        }
        h.timeline.run(until: 6.0)
        #expect(h.logs.contains { $0.contains("PS5 confirmed: target 33.0 Mbps.") })
    }

    @Test func aStockTargetIsStillRefusedOnTheLowestProfile() {
        let h = Harness(profile: .mbps35)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(Frames.startup) }
        for (index, at) in [1.3, 1.8, 2.3].enumerated() {
            h.timeline.at(at) { h.transport.capture(Frames.report(25_000_000 + UInt64(index) * 1000)) }
        }
        h.timeline.run(until: 6.0)
        #expect(h.logs.contains { $0.contains("PS5 did not accept the boost: target 25.0 Mbps.") })
    }

    @Test func aNearbySettingsFieldSizeIsEditedAndLogged() throws {
        let h = Harness(confirm: false)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(startup(fieldSize: 2300)) }
        h.timeline.run(until: 2.0)
        #expect(try h.requestedBitrate() == "1e+05")
        #expect(h.logs.contains { $0.contains("settings field 2300 bytes.") })
    }

    @Test func aDistantSettingsFieldSizeIsLeftAloneAndLogged() {
        let h = Harness(confirm: false)
        h.timeline.at(0.5) { h.transport.capture(Frames.search) }
        h.timeline.at(1.0) { h.transport.capture(startup(fieldSize: 2320)) }
        h.timeline.at(1.1) { h.transport.capture(startup(fieldSize: 2320)) }
        h.timeline.run(until: 2.0)
        #expect(h.last.counts.editedRequests == 0)
        #expect(h.logs.filter { $0 == "Startup request not edited: its settings field is 2320 bytes; the edit accepts 2280-2312." }.count == 1)
    }
}
