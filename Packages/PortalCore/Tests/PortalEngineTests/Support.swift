import Foundation
import PortalCore
import PortalEngine

final class VirtualTimeline: Timeline, @unchecked Sendable {
    private(set) var time: TimeInterval = 0
    private struct Item {
        let due: TimeInterval
        let order: Int
        let block: @Sendable () -> Void
    }
    private var items: [Item] = []
    private var order = 0

    var pending: Int { items.count }

    func now() -> TimeInterval { time }

    func schedule(after delay: TimeInterval, _ block: @escaping @Sendable () -> Void) {
        items.append(Item(due: time + max(0, delay), order: order, block: block))
        order += 1
        items.sort { ($0.due, $0.order) < ($1.due, $1.order) }
    }

    func at(_ moment: TimeInterval, _ block: @escaping @Sendable () -> Void) {
        schedule(after: moment - time, block)
    }

    func run(until end: TimeInterval) {
        while let next = items.first, next.due <= end + 1e-9 {
            items.removeFirst()
            time = max(time, next.due)
            next.block()
        }
        time = max(time, end)
    }
}

final class FakeTransport: PacketTransport, @unchecked Sendable {
    final class Handle: CaptureHandle, @unchecked Sendable {
        let index: Int
        let interface: String
        let filter: String
        var onPacket: (@Sendable ([UInt8], TimeInterval?) -> Void)?
        var onError: (@Sendable (String) -> Void)?
        private(set) var closed = false
        weak var owner: FakeTransport?

        init(index: Int, interface: String, filter: String, owner: FakeTransport) {
            self.index = index
            self.interface = interface
            self.filter = filter
            self.owner = owner
        }

        func send(_ frame: [UInt8]) throws {
            try owner?.record(frame, from: index)
        }

        func close() {
            closed = true
        }
    }

    struct Sent: Equatable {
        var at: TimeInterval
        var handle: Int
        var frame: [UInt8]
    }

    struct Kind: Equatable {
        var portalRedirects: [TimeInterval] = []
        var portalRepairs: [TimeInterval] = []
        var ps5Redirects: [TimeInterval] = []
        var ps5Repairs: [TimeInterval] = []
        var questions: [TimeInterval] = []
        var toPS5: [Sent] = []
        var toPortal: [Sent] = []
    }

    let timeline: VirtualTimeline
    private(set) var handles: [Handle] = []
    private(set) var sent: [Sent] = []
    var openErrors: [String: TransportError] = [:]
    var sendError: TransportError?

    init(timeline: VirtualTimeline) {
        self.timeline = timeline
    }

    func open(interface: String, filter: String) throws -> any CaptureHandle {
        for (needle, error) in openErrors where filter.contains(needle) { throw error }
        let handle = Handle(index: handles.count, interface: interface, filter: filter, owner: self)
        handles.append(handle)
        return handle
    }

    private func record(_ frame: [UInt8], from index: Int) throws {
        if let sendError { throw sendError }
        sent.append(Sent(at: timeline.time, handle: index, frame: frame))
    }

    func capture(_ frame: [UInt8], capturedAgo: TimeInterval = 0, handle: Int = 0) {
        handles[handle].onPacket?(frame, timeline.time - capturedAgo)
    }

    func breakCapture(_ reason: String = "device not configured", handle: Int = 0) {
        handles[handle].onError?(reason)
    }

    var allClosed: Bool { handles.allSatisfy(\.closed) }

    var kinds: Kind {
        var kinds = Kind()
        for item in sent where item.handle == 0 {
            let frame = item.frame
            if frame.count >= 42, frame[12] == 0x08, frame[13] == 0x06 {
                let reply = Arp.addresses(in: frame)!
                if reply.operation == 1 {
                    kinds.questions.append(item.at)
                } else if reply.senderIP == Frames.state.ps5IP {
                    if reply.senderMAC == Frames.state.ps5MAC { kinds.portalRepairs.append(item.at) } else { kinds.portalRedirects.append(item.at) }
                } else if reply.senderIP == Frames.state.portalIP {
                    if reply.senderMAC == Frames.state.portalMAC { kinds.ps5Repairs.append(item.at) } else { kinds.ps5Redirects.append(item.at) }
                }
            } else if frame.count >= 6, frame[0..<6].elementsEqual(Frames.state.ps5MAC.bytes) {
                kinds.toPS5.append(item)
            } else if frame.count >= 6, frame[0..<6].elementsEqual(Frames.state.portalMAC.bytes) {
                kinds.toPortal.append(item)
            }
        }
        return kinds
    }
}

enum Frames {
    static let ownMAC = MACAddress("02:00:00:00:00:01")!
    static let ps5MAC = MACAddress("02:00:00:00:00:02")!
    static let portalMAC = MACAddress("02:00:00:00:00:03")!
    static let ps5IP = IPv4Address("192.0.2.10")!
    static let portalIP = IPv4Address("192.0.2.20")!
    static let state = PeerState(interface: "en0", ownMAC: ownMAC, ps5MAC: ps5MAC, portalMAC: portalMAC, ps5IP: ps5IP, portalIP: portalIP)

    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var out: [UInt8] = []
        while value > 127 {
            out.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        return out + [UInt8(value)]
    }

    static func field(_ key: UInt64, _ value: some Sequence<UInt8>) -> [UInt8] {
        let bytes = Array(value)
        return varint(key * 8 + 2) + varint(UInt64(bytes.count)) + bytes
    }

    static func field(_ key: UInt64, _ value: UInt64) -> [UInt8] {
        varint(key * 8) + varint(value)
    }

    static func fixture() -> (packet: [UInt8], plain: [UInt8], stream: [UInt8], position: Int) {
        let plain = [UInt8](repeating: 0x20, count: 334) + Array("25000".utf8) + [UInt8](repeating: 0x20, count: 1721 - 339)
        let stream = (0..<plain.count).map { UInt8(($0 * 19 + 31) % 256) }
        let cipher = zip(plain, stream).map(^)
        let base64 = StartupEdit.encodeBase64(cipher)
        let message = field(1, 0) + field(2, field(1, 20) + field(2, Array("synthetic".utf8)) + field(3, base64) + field(4, []))
        let data = [0, 0, 0, 7] + [UInt8](repeating: 0, count: 4) + [0] + Array(message.prefix(1200))
        let length = data.count + 4
        let packet = [0] + Array("tagg".utf8) + [UInt8](repeating: 0, count: 8) + [0, 0, UInt8(length >> 8), UInt8(length & 0xff)] + data
        let head = Array(base64.prefix(20))
        let position = (0...(packet.count - head.count)).first { Array(packet[$0..<($0 + head.count)]) == head }!
        return (packet, plain, stream, position)
    }

    static func checksum(_ bytes: [UInt8]) -> UInt16 { internetChecksum(bytes) }

    static func udp(source: MACAddress, destination: MACAddress, from: IPv4Address, to: IPv4Address, sourcePort: UInt16, destinationPort: UInt16, payload: [UInt8]) -> [UInt8] {
        var udp: [UInt8] = [UInt8(sourcePort >> 8), UInt8(sourcePort & 0xff), UInt8(destinationPort >> 8), UInt8(destinationPort & 0xff),
                            UInt8((payload.count + 8) >> 8), UInt8((payload.count + 8) & 0xff), 0, 0] + payload
        let pseudo = from.bytes + to.bytes + [0, 0x11, UInt8(udp.count >> 8), UInt8(udp.count & 0xff)]
        udp[6] = UInt8(checksum(pseudo + udp) >> 8)
        udp[7] = UInt8(checksum(pseudo + udp) & 0xff)
        var ip: [UInt8] = [0x45, 0, UInt8((udp.count + 20) >> 8), UInt8((udp.count + 20) & 0xff), 0, 1, 0, 0, 64, 17, 0, 0] + from.bytes + to.bytes
        let sum = checksum(ip)
        ip[10] = UInt8(sum >> 8)
        ip[11] = UInt8(sum & 0xff)
        return destination.bytes + source.bytes + [0x08, 0x00] + ip + udp
    }

    static func quality(_ target: UInt64) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 26)
        header[14] = 1
        return header + field(1, 16) + field(17, field(1, target))
    }

    static var broadcast: [UInt8] { [UInt8](repeating: 0xff, count: 6) }

    static var search: [UInt8] {
        udp(source: portalMAC, destination: MACAddress(bytes: broadcast)!, from: portalIP, to: IPv4Address("255.255.255.255")!,
            sourcePort: 53028, destinationPort: 9302, payload: Array("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n".utf8))
    }

    static func search(from ip: IPv4Address) -> [UInt8] {
        udp(source: portalMAC, destination: MACAddress(bytes: broadcast)!, from: ip, to: IPv4Address("255.255.255.255")!,
            sourcePort: 53028, destinationPort: 9302, payload: Array("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n".utf8))
    }

    static var startup: [UInt8] {
        udp(source: portalMAC, destination: ownMAC, from: portalIP, to: ps5IP, sourcePort: 50000, destinationPort: 9296, payload: fixture().packet)
    }

    static var button: [UInt8] {
        udp(source: portalMAC, destination: ownMAC, from: portalIP, to: ps5IP, sourcePort: 50000, destinationPort: 9296, payload: Array("controller input".utf8))
    }

    static func report(_ target: UInt64) -> [UInt8] {
        udp(source: ps5MAC, destination: ownMAC, from: ps5IP, to: portalIP, sourcePort: 50000, destinationPort: 9296, payload: quality(target))
    }

    static func arpReply(from mac: MACAddress, address: IPv4Address, to: MACAddress) -> [UInt8] {
        to.bytes + mac.bytes + [0x08, 0x06, 0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x02]
            + mac.bytes + address.bytes + to.bytes + address.bytes
    }

    static func payload(of frame: [UInt8]) -> [UInt8] {
        let ip = Array(frame.dropFirst(14))
        let header = Int(ip[0] & 15) * 4
        let udp = Array(ip.dropFirst(header))
        return Array(udp.dropFirst(8))
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
