import Foundation
import Testing
@testable import PortalCore

struct Mismatches {
    private(set) var count = 0
    private var examples: [String] = []

    mutating func add(_ description: String) {
        count += 1
        if examples.count < 8 { examples.append(description) }
    }

    var isEmpty: Bool { count == 0 }

    var summary: String { "\(count) mismatches, first ones: " + examples.joined(separator: " | ") }
}

struct GoldenTests {
    @Test func forwardedFramesMatchPython() throws {
        let golden = try Golden.load("transform")
        let state = try Golden.state(golden)
        let cases = try #require(golden["cases"] as? [Golden.JSON])
        var mismatches = Mismatches()
        var edited = 0
        for (index, example) in cases.enumerated() {
            let name = "\(index) \(example["name"] ?? "")"
            guard let frame = Golden.hex(example["frame"]), let active = Golden.bool(example["active"]),
                  let delta = Golden.hex(example["delta"]) else {
                mismatches.add("\(name): unreadable case")
                continue
            }
            let result = PacketTransform.transform(frame: frame, state: state, active: active, edit: StartupEdit(delta: delta))
            let expected = example["expect"] as? Golden.JSON
            switch (result, expected) {
            case (nil, nil):
                break
            case (let result?, let expected?):
                if result.outbound != Golden.hex(expected["out"]) {
                    mismatches.add("\(name): outbound differs")
                }
                if result.payload != Golden.hex(expected["payload"]) {
                    mismatches.add("\(name): payload differs")
                }
                if result.direction.rawValue != Golden.string(expected["direction"]) || result.changed != Golden.bool(expected["changed"]) {
                    mismatches.add("\(name): direction or changed differs")
                }
                if result.changed { edited += 1 }
            default:
                mismatches.add("\(name): one side forwarded, the other did not")
            }
        }
        #expect(!cases.isEmpty)
        #expect(edited == 28, "the corpus should contain the 28 edited frames")
        #expect(mismatches.isEmpty, Comment("\(mismatches.summary), of \(cases.count) frames"))
    }

    @Test func editedUDPChecksumsAreValid() throws {
        let golden = try Golden.load("transform")
        let state = try Golden.state(golden)
        let cases = try #require(golden["cases"] as? [Golden.JSON])
        var checked = 0
        for (index, example) in cases.enumerated() {
            guard let frame = Golden.hex(example["frame"]), let active = Golden.bool(example["active"]),
                  let delta = Golden.hex(example["delta"]),
                  let result = PacketTransform.transform(frame: frame, state: state, active: active, edit: StartupEdit(delta: delta)),
                  result.changed else { continue }
            let forwarded = result.outbound
            let ip = Array(forwarded.dropFirst(14))
            let headerLength = Int(ip[0] & 15) * 4
            let udp = Array(ip.dropFirst(headerLength))
            let pseudo = Array(ip[12..<20]) + [0, 0x11, UInt8(udp.count >> 8), UInt8(udp.count & 0xff)]
            #expect(internetChecksum(pseudo + udp) == 0, "frame \(index): the UDP checksum does not verify")
            #expect(Array(forwarded[14..<14 + headerLength]) == Array(frame[14..<14 + headerLength]), "frame \(index): IP header changed")
            #expect(udp.count == Int(ip[2]) << 8 | Int(ip[3]) - headerLength, "frame \(index): length changed")
            checked += 1
        }
        #expect(checked == 28)
    }

    @Test func startupEditsMatchPython() throws {
        let golden = try Golden.load("mutate")
        let cases = try #require(golden["cases"] as? [Golden.JSON])
        var mismatches = Mismatches()
        for (index, example) in cases.enumerated() {
            let name = "\(index) \(example["name"] ?? "")"
            guard var data = Golden.hex(example["data"]), let profile = Golden.string(example["profile"]),
                  let expected = example["expect"] as? Golden.JSON, let changed = Golden.bool(expected["changed"]) else {
                mismatches.add("\(name): unreadable case")
                continue
            }
            let edited = BitrateProfile(rawValue: profile)?.edit.apply(to: &data) ?? false
            if example["name"] as? String == "length field off by one" {
                guard var reference = cases.first.flatMap({ $0["expect"] as? Golden.JSON }).flatMap({ Golden.hex($0["data"]) }) else {
                    mismatches.add("\(name): no reference edit")
                    continue
                }
                reference[45] = 0xf7
                if !edited || data != reference { mismatches.add("\(name): a nearby field size should be edited") }
                continue
            }
            if edited != changed || data != Golden.hex(expected["data"]) {
                mismatches.add("\(name): changed \(edited), expected \(changed)")
            }
        }
        #expect(mismatches.isEmpty, Comment("\(mismatches.summary), of \(cases.count) packets"))
    }

    @Test func everyCiphertextSliceMatchesPython() throws {
        let golden = try Golden.load("mutate_slices")
        guard let template = Golden.hex(golden["template"]), let offset = Golden.int(golden["slice_offset"]),
              let slices = golden["slices"] as? [String: [[Any]]] else {
            Issue.record("unreadable slices file")
            return
        }
        for profile in [BitrateProfile.mbps65, .mbps100, .mbps200] {
            guard let rows = slices[profile.rawValue] else {
                Issue.record("no slices for profile \(profile)")
                continue
            }
            var mismatches = Mismatches()
            var changedCount = 0
            for row in rows {
                guard row.count == 3, let slice = Golden.string(row[0]), let changed = Golden.bool(row[1]),
                      let expectedOut = Golden.hex(row[2]) else {
                    mismatches.add("unreadable row \(row)")
                    continue
                }
                var data = template
                let range = offset..<offset + slice.utf8.count
                data.replaceSubrange(range, with: Array(slice.utf8))
                let input = data
                let edited = profile.edit.apply(to: &data)
                if changed { changedCount += 1 }
                let expectedData = changed ? Array(input[..<offset]) + expectedOut + Array(input[range.upperBound...]) : input
                if edited != changed || data != expectedData {
                    mismatches.add("slice \(slice.debugDescription): changed \(edited), expected \(changed)")
                }
            }
            #expect(!rows.isEmpty)
            #expect(changedCount > 20, "profile \(profile) should have many editable slices")
            #expect(mismatches.isEmpty, Comment("profile \(profile): \(mismatches.summary), of \(rows.count) slices"))
        }
    }

    @Test func ps5MessagesMatchPython() throws {
        let golden = try Golden.load("observe")
        let cases = try #require(golden["cases"] as? [Golden.JSON])
        var mismatches = Mismatches()
        var withEvents = 0
        for (index, example) in cases.enumerated() {
            guard let data = Golden.hex(example["data"]), let expected = example["expect"] as? [Golden.JSON] else {
                mismatches.add("\(index): unreadable case")
                continue
            }
            let actual = PS5Messages.observe(data).map(ps5EventJSON)
            if !expected.isEmpty { withEvents += 1 }
            if actual.count != expected.count {
                mismatches.add("\(index) \(example["name"] ?? ""): \(actual.count) events, expected \(expected.count)")
                continue
            }
            for (one, other) in zip(actual, expected) {
                for key in Set(one.keys).union(other.keys) where !Golden.equal(one[key] ?? NSNull(), other[key] ?? NSNull()) {
                    mismatches.add("\(index) \(example["name"] ?? ""): \(key) is \(String(describing: one[key])), expected \(other[key] ?? "null")")
                }
            }
        }
        #expect(withEvents == 52)
        #expect(mismatches.isEmpty, Comment("\(mismatches.summary), of \(cases.count) payloads"))
    }

    @Test func protobufReadersMatchPython() throws {
        let golden = try Golden.load("protobuf")
        var mismatches = Mismatches()

        for (index, example) in try #require(golden["fields"] as? [Golden.JSON]).enumerated() {
            guard let data = Golden.hex(example["data"]), let expected = example["expect"] as? Golden.JSON else {
                mismatches.add("fields \(index): unreadable")
                continue
            }
            do {
                let fields = try Protobuf.fields(data)
                guard let ok = expected["ok"] as? Golden.JSON else {
                    mismatches.add("fields \(index): parsed, expected error \(expected["error"] ?? "")")
                    continue
                }
                var actual: [String: FieldValue] = [:]
                for (key, value) in fields { actual[key.description] = value }
                if actual.count != ok.count {
                    mismatches.add("fields \(index): \(actual.count) fields, expected \(ok.count)")
                }
                for (key, value) in ok where actual[key] != GoldenValue(value).fieldValue {
                    mismatches.add("fields \(index): field \(key) is \(String(describing: actual[key])), expected \(value)")
                }
            } catch let error as ProtobufError {
                if Golden.string(expected["error"]) != error.pythonText {
                    mismatches.add("fields \(index): error \(error.pythonText), expected \(expected["error"] ?? "none")")
                }
            }
        }

        for (index, example) in try #require(golden["readvar"] as? [Golden.JSON]).enumerated() {
            guard let data = Golden.hex(example["data"]), let position = Golden.int(example["pos"]),
                  let expected = example["expect"] as? Golden.JSON else {
                mismatches.add("readvar \(index): unreadable")
                continue
            }
            do {
                let (value, end) = try Protobuf.readVarint(data, from: position)
                if value.description != Golden.string(expected["value"]) || end != Golden.int(expected["pos"]) {
                    mismatches.add("readvar \(index): \(value) at \(end), expected \(expected)")
                }
            } catch let error as ProtobufError {
                if Golden.string(expected["error"]) != error.pythonText {
                    mismatches.add("readvar \(index): error \(error.pythonText), expected \(expected["error"] ?? "none")")
                }
            }
        }

        for (index, example) in try #require(golden["checksum"] as? [Golden.JSON]).enumerated() {
            guard let data = Golden.hex(example["data"]), let expected = Golden.int(example["expect"]) else {
                mismatches.add("checksum \(index): unreadable")
                continue
            }
            if Int(internetChecksum(data)) != expected { mismatches.add("checksum \(index): \(internetChecksum(data)), expected \(expected)") }
        }
        #expect(mismatches.isEmpty, Comment(rawValue: mismatches.summary))
    }

    @Test func searchDetectionMatchesPython() throws {
        let golden = try Golden.load("search")
        let cases = try #require(golden["cases"] as? [Golden.JSON])
        var mismatches = Mismatches()
        var found = 0
        for (index, example) in cases.enumerated() {
            guard let frame = Golden.hex(example["frame"]), let portalMAC = Golden.string(example["portal_mac"]),
                  let portalIP = Golden.string(example["portal_ip"]), let expected = Golden.bool(example["expect"]) else {
                mismatches.add("\(index): unreadable case")
                continue
            }
            let state = PeerState(interface: "en0", ownMAC: MACAddress("02:00:00:00:00:01")!, ps5MAC: MACAddress("02:00:00:00:00:02")!,
                                  portalMAC: MACAddress(portalMAC)!, ps5IP: IPv4Address("192.0.2.10")!, portalIP: IPv4Address(portalIP)!)
            let actual = PacketTransform.isSearch(frame: frame, state: state)
            if actual { found += 1 }
            let fromAnotherAddress = PacketTransform.searchSource(frame: frame).map { $0 != IPv4Address(portalIP)! } ?? false
            if actual != expected, !(actual && !expected && fromAnotherAddress) {
                mismatches.add("\(index) \(example["name"] ?? ""): \(actual), expected \(expected)")
            }
        }
        #expect(found > 40 && found < cases.count, "the corpus should hold both searches and other frames")
        #expect(mismatches.isEmpty, Comment("\(mismatches.summary), of \(cases.count) frames"))
    }

    @Test func arpFramesAndCaptureFilterMatchPython() throws {
        let golden = try Golden.load("arp")
        let state = try Golden.state(golden)
        let frames = try #require(golden["frames"] as? Golden.JSON)
        #expect(Arp.toPortal(state, repair: false) == Golden.hex(frames["portal_redirect"]))
        #expect(Arp.toPortal(state, repair: true) == Golden.hex(frames["portal_repair"]))
        let startup = try #require(frames["startup_sends"] as? [String])
        #expect(startup.count == 6)
        for (index, frame) in startup.enumerated() {
            let toPS5 = index % 2 == 1
            #expect(Golden.hex(frame) == (toPS5 ? Arp.toPS5(state, repair: true) : Arp.toPortal(state, repair: true)), "startup frame \(index)")
        }
        let python = try #require(Golden.string(golden["capture_filter"]))
        #expect(python == "(ether src \(state.portalMAC) and ip and src host \(state.portalIP) and "
            + "(udp dst port 9302 or (ether dst \(state.ownMAC) and dst host \(state.ps5IP)))) or "
            + "(ether src \(state.ps5MAC) and ether dst \(state.ownMAC) and ip and src host \(state.ps5IP) and dst host \(state.portalIP))")
        #expect(CaptureFilter.main(state) == "(ether src \(state.portalMAC) and ip and udp dst port 9302) or "
            + "(ether src \(state.portalMAC) and ip and src host \(state.portalIP) and ether dst \(state.ownMAC) and dst host \(state.ps5IP)) or "
            + "(ether src \(state.ps5MAC) and ether dst \(state.ownMAC) and ip and src host \(state.ps5IP) and dst host \(state.portalIP))")
    }
}
