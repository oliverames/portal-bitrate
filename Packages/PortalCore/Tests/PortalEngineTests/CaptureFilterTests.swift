import Foundation
import Testing
import PortalCore
@testable import PortalEngine

enum Pcap {
    static func write(_ frames: [[UInt8]]) -> Data {
        var data = Data()
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: [0xd4, 0xc3, 0xb2, 0xa1])
        u16(2)
        u16(4)
        u32(0)
        u32(0)
        u32(65535)
        u32(1)
        for (index, frame) in frames.enumerated() {
            u32(UInt32(index))
            u32(0)
            u32(UInt32(frame.count))
            u32(UInt32(frame.count))
            data.append(contentsOf: frame)
        }
        return data
    }

    static func read(_ data: Data) -> [[UInt8]] {
        let bytes = [UInt8](data)
        guard bytes.count >= 24 else { return [] }
        let little = Array(bytes[0..<4]) == [0xd4, 0xc3, 0xb2, 0xa1]
        func u32(_ offset: Int) -> UInt32 {
            let part = Array(bytes[offset..<offset + 4])
            return little
                ? UInt32(part[0]) | UInt32(part[1]) << 8 | UInt32(part[2]) << 16 | UInt32(part[3]) << 24
                : UInt32(part[3]) | UInt32(part[2]) << 8 | UInt32(part[1]) << 16 | UInt32(part[0]) << 24
        }
        var frames: [[UInt8]] = []
        var offset = 24
        while offset + 16 <= bytes.count {
            let length = Int(u32(offset + 8))
            let start = offset + 16
            guard start + length <= bytes.count else { break }
            frames.append(Array(bytes[start..<start + length]))
            offset = start + length
        }
        return frames
    }

    static func select(_ frames: [[UInt8]], filter: String, in folder: URL) throws -> [[UInt8]] {
        let input = folder.appendingPathComponent("in.pcap"), output = folder.appendingPathComponent("out.pcap")
        try write(frames).write(to: input)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/tcpdump")
        process.arguments = ["-r", input.path, "-w", output.path, filter]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, Comment(rawValue: "tcpdump failed: \(text)"))
        return try read(Data(contentsOf: output))
    }
}

@Suite(.enabled(if: FileManager.default.fileExists(atPath: "/usr/sbin/tcpdump"))) struct CaptureFilterTests {
    static let stranger = MACAddress("02:00:00:00:00:77")!

    static var traffic: [(name: String, frame: [UInt8], kept: Bool)] {
        [
            ("search", Frames.search, true),
            ("startup request", Frames.startup, true),
            ("PS5 report", Frames.report(97_087_000), true),
            ("controller input", Frames.button, true),
            ("PS5 to another host", Frames.udp(source: Frames.ps5MAC, destination: Frames.ownMAC, from: Frames.ps5IP, to: IPv4Address("192.0.2.99")!, sourcePort: 50000, destinationPort: 9296, payload: [1]), false),
            ("PS5 direct to the Portal", Frames.udp(source: Frames.ps5MAC, destination: Frames.portalMAC, from: Frames.ps5IP, to: Frames.portalIP, sourcePort: 50000, destinationPort: 9296, payload: [1]), false),
            ("PS5 addresses from another device", Frames.udp(source: stranger, destination: Frames.ownMAC, from: Frames.ps5IP, to: Frames.portalIP, sourcePort: 50000, destinationPort: 9296, payload: [1]), false),
            ("Portal with another address", Frames.udp(source: Frames.portalMAC, destination: Frames.ownMAC, from: IPv4Address("192.0.2.99")!, to: Frames.ps5IP, sourcePort: 50000, destinationPort: 9296, payload: [1]), false),
            ("Portal broadcast on another port", Frames.udp(source: Frames.portalMAC, destination: MACAddress(bytes: Frames.broadcast)!, from: Frames.portalIP, to: IPv4Address("255.255.255.255")!, sourcePort: 53028, destinationPort: 987, payload: Array("SRCH".utf8)), false),
            ("a frame the relay itself sent", Arp.toPortal(Frames.state, repair: false), false),
            ("ARP reply", Frames.arpReply(from: Frames.ps5MAC, address: Frames.ps5IP, to: Frames.ownMAC), false),
        ]
    }

    @Test func mainFilterKeepsSearchStartupAndPS5RepliesOnly() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = try Pcap.select(Self.traffic.map(\.frame), filter: CaptureFilter.main(Frames.state), in: folder)
        #expect(kept == Self.traffic.filter(\.kept).map(\.frame))
    }

    @Test func addressFilterKeepsRepliesAboutTheTwoDevices() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let frames: [(name: String, frame: [UInt8], kept: Bool)] = [
            ("the PS5", Frames.arpReply(from: Frames.ps5MAC, address: Frames.ps5IP, to: Frames.ownMAC), true),
            ("the Portal", Frames.arpReply(from: Frames.portalMAC, address: Frames.portalIP, to: Frames.ownMAC), true),
            ("someone else on the PS5's address", Frames.arpReply(from: Self.stranger, address: Frames.ps5IP, to: Frames.ownMAC), true),
            ("another address", Frames.arpReply(from: Self.stranger, address: IPv4Address("192.0.2.99")!, to: Frames.ownMAC), false),
            ("a question", Arp.whoHas(Frames.ps5IP, from: Frames.ownMAC, senderIP: nil), false),
            ("an IP frame", Frames.startup, false),
        ]
        let kept = try Pcap.select(frames.map(\.frame), filter: CaptureFilter.addressReplies(Frames.state), in: folder)
        #expect(kept == frames.filter(\.kept).map(\.frame))
    }

    @Test func pcapRoundTrip() {
        #expect(Pcap.read(Pcap.write([])) == [])
        let frames = [Frames.search, Frames.button, [UInt8](repeating: 7, count: 60)]
        #expect(Pcap.read(Pcap.write(frames)) == frames)
    }
}
