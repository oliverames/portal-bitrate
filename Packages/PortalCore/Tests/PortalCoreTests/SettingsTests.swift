import Foundation
import Testing
@testable import PortalCore

@Suite struct SettingsTests {
    @Test func readsIPv4AddressesStrictly() {
        #expect(IPv4Address("192.0.2.10") != nil)
        #expect(IPv4Address("192.0.2.256") == nil)
        #expect(IPv4Address("192.0.2") == nil)
        #expect(IPv4Address("192.0.2.1; rm") == nil)
        #expect(IPv4Address("١٩٢.0.2.1") == nil)
        #expect(IPv4Address("01.2.3.4") == nil)
        #expect(IPv4Address(" 192.0.2.1") == nil)
        #expect(IPv4Address("192.0.2.1.") == nil)
        #expect(IPv4Address("192.0.2.10")?.description == "192.0.2.10")
    }

    @Test func separatesUnicastFromOtherAddresses() {
        for text in ["192.168.10.1", "169.254.1.1", "10.0.0.1"] {
            #expect(IPv4Address(text)?.isUnicast == true, Comment(rawValue: text))
        }
        for text in ["224.0.0.1", "239.1.1.1", "127.0.0.1", "0.0.0.0", "240.0.0.1", "255.255.255.255"] {
            #expect(IPv4Address(text)?.isUnicast == false, Comment(rawValue: text))
        }
    }

    @Test func readsHardwareAddresses() {
        #expect(MACAddress("00:00:5E:00:53:01")?.description == "00:00:5e:00:53:01")
        #expect(MACAddress("00:00:5e:00:53") == nil)
        #expect(MACAddress("00:00:5e:00:53:0g") == nil)
        #expect(MACAddress("0:00:5e:00:53:01") == nil)
        #expect(MACAddress("00-00-5e-00-53-01") == nil)
        #expect(MACAddress.device("00:00:5e:00:53:01") != nil)
        #expect(MACAddress.device("01:00:5e:00:53:01") == nil)
        #expect(MACAddress.device("00:00:00:00:00:00") == nil)
    }

    @Test func hexRoundTrips() {
        #expect([UInt8](hex: "00ff10") == [0x00, 0xff, 0x10])
        #expect([UInt8](hex: "0ff") == nil)
        #expect([UInt8](hex: "zz") == nil)
        #expect([UInt8]([0xde, 0xad, 0xbe, 0xef]).hex == "deadbeef")
    }

    @Test func settingsProblemsComeInOrder() {
        var settings = RelaySettings(ps5IP: "192.0.2.10", ps5MAC: "00:00:5e:00:53:01", portalIP: "192.0.2.20",
                                    portalMAC: "00:00:5e:00:53:02", adapterMAC: "00:00:5e:00:53:05")
        #expect(settings.problem == nil)
        #expect(settings.normalized == settings)
        settings.ps5IP = "192.0.2.300"
        #expect(settings.problem == "PS5 IP address is not an IPv4 address.")
        settings.ps5IP = "224.0.0.9"
        #expect(settings.problem == "PS5 IP address must be a unicast address.")
        settings.ps5IP = "192.0.2.20"
        #expect(settings.problem == "The PS5 and Portal need different addresses.")
        settings.ps5IP = "192.0.2.10"
        settings.portalMAC = "zz:00:5e:00:53:02"
        #expect(settings.problem == "Portal hardware address is not a hardware address like 00:11:22:33:44:55.")
        settings.portalMAC = "00:00:5E:00:53:01"
        #expect(settings.problem == "The PS5, the Portal and this Mac's adapter need different hardware addresses.")
        settings.portalMAC = "00:00:5E:00:53:02"
        settings.adapterMAC = "00:00:5e:00:53:02"
        #expect(settings.problem == "The PS5, the Portal and this Mac's adapter need different hardware addresses.")
        settings.adapterMAC = "00:00:5E:00:53:05"
        #expect(settings.problem == nil)
        #expect(settings.normalized.portalMAC == "00:00:5e:00:53:02")
    }

    @Test func settingsRoundTripThroughJSON() throws {
        let settings = RelaySettings(enabled: false, profile: .mbps200, confirm: false, ps5IP: "192.0.2.10",
                                     ps5MAC: "00:00:5e:00:53:01", portalIP: "192.0.2.20", portalMAC: "00:00:5e:00:53:02",
                                     adapterMAC: "00:00:5e:00:53:05")
        let data = try RelayCoding.encoder.encode(settings)
        #expect(try RelayCoding.decoder.decode(RelaySettings.self, from: data) == settings)
    }

    @Test func missedBoostClearsAfterALaterEdit() {
        let formatter = ISO8601DateFormatter()
        let missed = formatter.date(from: "2026-11-29T18:10:30Z")!
        let earlier = formatter.date(from: "2026-11-29T18:09:00Z")!
        let later = formatter.date(from: "2026-11-29T18:14:08Z")!
        #expect(RelayStatus.missedBoost(unmatched: missed, edited: nil) == missed)
        #expect(RelayStatus.missedBoost(unmatched: missed, edited: earlier) == missed)
        #expect(RelayStatus.missedBoost(unmatched: missed, edited: later) == nil)
        #expect(RelayStatus.missedBoost(unmatched: nil, edited: nil) == nil)
    }

    private func status(_ state: RelayStatus.State = .running, enabled: Bool = true, inPath: Bool = false, needsSetup: Bool? = nil,
                        build: String = "50") -> RelayStatus {
        RelayStatus(state: state, enabled: enabled, profile: .mbps65, confirm: true, inPath: inPath, needsSetup: needsSetup,
                    buildVersion: build, startedAt: Date())
    }

    @Test func theChoiceFollowsWhatIsTurnedOn() {
        for state in [RelayStatus.State.running, .waiting, .error, .stopped] {
            #expect(status(state).choice == "65", Comment(rawValue: state.rawValue))
            #expect(!status(state).isInEffect("off"), Comment(rawValue: state.rawValue))
            #expect(status(state).isInEffect("65") == (state == .running), Comment(rawValue: state.rawValue))
        }
        #expect(!status().isInEffect("100"))
        #expect(status(.disabled, enabled: false).isInEffect("off"))
        #expect(status(.waiting, enabled: false).isInEffect("off"))
        #expect(!status(.disabled, enabled: false).isInEffect("65"))
        #expect(status(.waiting, needsSetup: true).choice == "off")
    }

    @Test(arguments: [true, false]) func savingDevicesKeepsTheRelaysOwnChoices(enabled: Bool) {
        let edited = RelaySettings(enabled: !enabled, profile: .mbps65, confirm: true, ps5IP: "192.0.2.10", ps5MAC: "00:00:5e:00:53:01",
                                   portalIP: "192.0.2.20", portalMAC: "00:00:5e:00:53:02", adapterMAC: "00:00:5e:00:53:05")
        var current = status(enabled: enabled)
        current.profile = .mbps200
        current.confirm = false
        current.keepAwake = true
        var expected = edited
        expected.enabled = enabled
        expected.profile = .mbps200
        expected.confirm = false
        expected.keepAwake = true
        #expect(current.settings(withDevicesFrom: edited) == expected)
        current.needsSetup = true
        expected.enabled = false
        #expect(current.settings(withDevicesFrom: edited) == expected)
    }

    @Test func onlyANewerInstalledAppRestartsTheRelayAndOnlyOnce() {
        #expect(status().shouldRestart(forApp: "51", installed: true, alreadyAsked: nil))
        #expect(status(build: "99").shouldRestart(forApp: "100", installed: true, alreadyAsked: "98"))
        #expect(!status().shouldRestart(forApp: "50", installed: true, alreadyAsked: nil))
        #expect(!status().shouldRestart(forApp: "49", installed: true, alreadyAsked: nil))
        #expect(!status().shouldRestart(forApp: "51", installed: false, alreadyAsked: nil))
        #expect(!status().shouldRestart(forApp: "51", installed: true, alreadyAsked: "50"))
        #expect(!status(inPath: true).shouldRestart(forApp: "51", installed: true, alreadyAsked: nil))
    }

    @Test func profilesCarryUpstreamKeys() {
        #expect(BitrateProfile.mbps65.delta == [0x04])
        #expect(BitrateProfile.mbps100.delta == [0x03, 0x50, 0x1b, 0x00, 0x05])
        #expect(BitrateProfile.mbps200.delta == [0x00, 0x50, 0x1b, 0x00, 0x05])
        #expect(BitrateProfile.mbps35.delta == [0x01])
        #expect(BitrateProfile.mbps45.delta == [0x06])
        #expect(BitrateProfile.mbps55.delta == [0x07])
        #expect(BitrateProfile.allCases.map(\.rawValue) == ["35", "45", "55", "65", "100", "200"])
        #expect(BitrateProfile.allCases.map(\.megabits) == [35, 45, 55, 65, 100, 200])
        #expect(BitrateProfile.recommended == .mbps65)
    }

    @Test func startupEditSliceArithmetic() {
        #expect(StartupEdit.sliceBounds(field: 47, offset: 334, deltaCount: 1) == (491, 495))
        #expect(StartupEdit.sliceBounds(field: 47, offset: 334, deltaCount: 5) == (491, 499))
    }

    @Test func base64FollowsPythonRules() throws {
        #expect(try StartupEdit.decodeBase64(Array("AA==".utf8)) == [0x00])
        #expect(try StartupEdit.decodeBase64(Array("AAA=".utf8)) == [0x00, 0x00])
        #expect(try StartupEdit.decodeBase64(Array("////".utf8)) == [0xff, 0xff, 0xff])
        for text in ["A===", "AA=A", "A=AA", "=AAA", "AA A", "AA-A", "AA\nA", "AAAAAA=A", "AAAA ==="] {
            #expect(throws: InvalidBase64.self, Comment(rawValue: text)) { try StartupEdit.decodeBase64(Array(text.utf8)) }
        }
        for raw in [[], [0x00], [0xff, 0x00], [0x01, 0x02, 0x03], [0xde, 0xad, 0xbe, 0xef, 0x00]] as [[UInt8]] {
            let text = String(decoding: StartupEdit.encodeBase64(raw), as: UTF8.self)
            #expect(try StartupEdit.decodeBase64(Array(text.utf8)) == raw, Comment(rawValue: text))
        }
    }
}

@Suite struct LegacySettingsTests {
    @Test func settingsSavedBeforeOptionalFieldsStillLoad() throws {
        let old = #"{"enabled":true,"profile":"65","confirm":true,"ps5IP":"192.0.2.10","ps5MAC":"02:00:00:00:00:02","portalIP":"192.0.2.20","portalMAC":"02:00:00:00:00:03","adapterMAC":"02:00:00:00:00:04","wifiFallback":true}"#
        let settings = try JSONDecoder().decode(RelaySettings.self, from: Data(old.utf8))
        #expect(settings.profile == .mbps65)
        #expect(settings.ps5IP == "192.0.2.10")
        #expect(settings.portalMAC == "02:00:00:00:00:03")
        #expect(settings.problem == nil)
    }

    @Test func keepAwakeIsOffForOlderSettingsAndOnlyHoldsWhileBoosting() throws {
        let old = #"{"enabled":true,"profile":"65","confirm":true,"ps5IP":"","ps5MAC":"02:00:00:00:00:02","portalIP":"","portalMAC":"02:00:00:00:00:03","adapterMAC":""}"#
        var settings = try JSONDecoder().decode(RelaySettings.self, from: Data(old.utf8))
        #expect(settings.keepAwake == nil)
        #expect(!settings.holdsMacAwake)
        settings.keepAwake = true
        #expect(settings.holdsMacAwake)
        settings.enabled = false
        #expect(!settings.holdsMacAwake)
    }
}

@Suite struct DiscoveryTests {
    let mac = MACAddress("02:00:00:00:00:01")!
    let ip = IPv4Address("192.0.2.200")!

    @Test func theQueryIsAValidBroadcastToTheRemotePlayPort() {
        let frame = Discovery.queryFrame(from: mac, ip: ip)
        #expect(frame.prefix(6).allSatisfy { $0 == 0xff })
        #expect(Array(frame[6..<12]) == mac.bytes)
        #expect(internetChecksum(Array(frame[14..<34])) == 0)
        let packet = Discovery.udp(frame)
        #expect(packet?.destinationPort == 9302)
        #expect(packet?.payload == Discovery.query)
        #expect(Discovery.searcher(in: frame) == nil)
    }

    @Test func anotherRelaysQueryIsNotASearcher() {
        let relayQuery = Discovery.queryFrame(from: MACAddress("00:e0:4c:00:00:01")!, ip: IPv4Address("192.0.2.200")!)
        #expect(Discovery.searcher(in: relayQuery) == nil)
        let portalSearch = Discovery.udpFrame(sourceMAC: MACAddress("c0:15:1b:00:00:01")!, destinationMAC: [UInt8](repeating: 0xff, count: 6),
                                              from: IPv4Address("192.0.2.20")!, to: IPv4Address("255.255.255.255")!,
                                              sourcePort: 53028, destinationPort: 9302, payload: Discovery.query)
        #expect(Discovery.searcher(in: portalSearch)?.mac == MACAddress("c0:15:1b:00:00:01")!)
        #expect(MACAddress("c0:15:1b:00:00:01")!.isSonyInteractive)
        #expect(MACAddress("78:c8:81:00:00:01")!.isSonyInteractive)
        #expect(!MACAddress("00:e0:4c:00:00:01")!.isSonyInteractive)
    }

    @Test func readsAConsolesAnswer() {
        let ps5 = MACAddress("78:c8:81:00:00:02")!
        let text = "HTTP/1.1 620 Server Standby\nhost-id:78C881000002\nhost-type:PS5\nhost-name:PS5-123\nhost-request-port:997\n"
        let frame = Discovery.udpFrame(sourceMAC: ps5, destinationMAC: mac.bytes, from: IPv4Address("192.0.2.10")!, to: ip,
                                       sourcePort: 9302, destinationPort: Discovery.replyPort, payload: Array(text.utf8))
        let console = Discovery.console(in: frame)
        #expect(console == Discovery.Console(mac: ps5, ip: IPv4Address("192.0.2.10")!, name: "PS5-123", type: "PS5"))
        #expect(Discovery.searcher(in: frame) == nil)
    }

    @Test func aConsolesNameIsPrintableAndOfBoundedLength() {
        func console(named name: String) -> Discovery.Console? {
            let text = "HTTP/1.1 200 Ok\nhost-type:PS5\u{200f}\nhost-name:\(name)\n"
            return Discovery.console(in: Discovery.udpFrame(
                sourceMAC: MACAddress("78:c8:81:00:00:02")!, destinationMAC: mac.bytes, from: IPv4Address("192.0.2.10")!, to: ip,
                sourcePort: 9302, destinationPort: Discovery.replyPort, payload: Array(text.utf8)))
        }
        #expect(console(named: "\u{1b}Den\u{7}\u{202e} é 居間 \u{9b}")?.name == "Den é 居間")
        #expect(console(named: String(repeating: "a", count: 1000))?.name == String(repeating: "a", count: Discovery.longestText))
        #expect(console(named: "\u{1b}\u{202e}")?.name == nil)
        #expect(console(named: "Den")?.type == "PS5")
    }
}
