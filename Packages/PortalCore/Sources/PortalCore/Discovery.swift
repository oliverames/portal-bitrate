public enum Discovery {
    public static let query = Array("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n".utf8)
    public static let replyPort: UInt16 = 9303

    public struct Console: Equatable, Sendable, Codable {
        public var mac: MACAddress
        public var ip: IPv4Address
        public var name: String?
        public var type: String?
        public init(mac: MACAddress, ip: IPv4Address, name: String?, type: String?) {
            self.mac = mac
            self.ip = ip
            self.name = name
            self.type = type
        }
    }

    public static func queryFrame(from mac: MACAddress, ip: IPv4Address, broadcast: IPv4Address = IPv4Address("255.255.255.255")!) -> [UInt8] {
        udpFrame(sourceMAC: mac, destinationMAC: [UInt8](repeating: 0xff, count: 6), from: ip, to: broadcast,
                 sourcePort: replyPort, destinationPort: PacketTransform.discoveryPort, payload: query)
    }

    public static func console(in frame: [UInt8]) -> Console? {
        guard let packet = udp(frame), packet.sourcePort == PacketTransform.discoveryPort,
              let text = String(bytes: packet.payload, encoding: .utf8), text.hasPrefix("HTTP/1.1"),
              let mac = MACAddress(bytes: Array(frame[6..<12])) else { return nil }
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Console(mac: mac, ip: packet.source, name: fields["host-name"].flatMap(cleaned), type: fields["host-type"].flatMap(cleaned))
    }

    public static let longestText = 64

    // These go into the log and the app, so only printable text of a bounded length is kept.
    static func cleaned(_ text: String) -> String? {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: continue
            default: kept.append(scalar)
            }
            if kept.count == longestText { break }
        }
        let result = String(kept).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    public static func searcher(in frame: [UInt8]) -> (mac: MACAddress, ip: IPv4Address)? {
        guard frame.count >= 6, frame.prefix(6).allSatisfy({ $0 == 0xff }), let packet = udp(frame),
              packet.destinationPort == PacketTransform.discoveryPort, packet.sourcePort != replyPort,
              packet.payload.starts(with: Array("SRCH".utf8)),
              let mac = MACAddress(bytes: Array(frame[6..<12])) else { return nil }
        return (mac, packet.source)
    }

    struct UDP {
        var source: IPv4Address
        var sourcePort: UInt16
        var destinationPort: UInt16
        var payload: [UInt8]
    }

    static func udp(_ frame: [UInt8]) -> UDP? {
        guard frame.count >= 42, frame[12] == 0x08, frame[13] == 0x00 else { return nil }
        let ip = Array(frame.dropFirst(14))
        let headerLength = Int(ip[0] & 15) * 4
        guard ip[0] >> 4 == 4, headerLength >= 20, ip[9] == 17, ip.count >= headerLength + 8,
              let source = IPv4Address(bytes: Array(ip[12..<16])) else { return nil }
        let udp = Array(ip[headerLength...])
        let length = Int(udp[4]) << 8 | Int(udp[5])
        let end = min(udp.count, max(8, length))
        return UDP(source: source, sourcePort: UInt16(udp[0]) << 8 | UInt16(udp[1]),
                   destinationPort: UInt16(udp[2]) << 8 | UInt16(udp[3]), payload: Array(udp[8..<end]))
    }

    static func udpFrame(sourceMAC: MACAddress, destinationMAC: [UInt8], from: IPv4Address, to: IPv4Address,
                         sourcePort: UInt16, destinationPort: UInt16, payload: [UInt8]) -> [UInt8] {
        let udpLength = 8 + payload.count
        let udp: [UInt8] = [UInt8(sourcePort >> 8), UInt8(sourcePort & 0xff), UInt8(destinationPort >> 8), UInt8(destinationPort & 0xff),
                            UInt8(udpLength >> 8), UInt8(udpLength & 0xff), 0, 0] + payload
        let total = 20 + udpLength
        var ip: [UInt8] = [0x45, 0, UInt8(total >> 8), UInt8(total & 0xff), 0, 0, 0, 0, 64, 17, 0, 0] + from.bytes + to.bytes
        let checksum = internetChecksum(ip)
        ip[10] = UInt8(checksum >> 8)
        ip[11] = UInt8(checksum & 0xff)
        return destinationMAC + sourceMAC.bytes + [0x08, 0x00] + ip + udp
    }
}

public struct Detection: Codable, Equatable, Sendable {
    public struct Searcher: Codable, Equatable, Sendable {
        public var mac: MACAddress
        public var ip: IPv4Address
        public var interface: String
        public init(mac: MACAddress, ip: IPv4Address, interface: String) {
            self.mac = mac
            self.ip = ip
            self.interface = interface
        }
    }
    public var consoles: [Discovery.Console] = []
    public var searchers: [Searcher] = []
    public init() {}

    /// The most consoles, and the most searchers, kept at once. Far more than a home has.
    public static let limit = 32

    public mutating func add(_ console: Discovery.Console) {
        guard consoles.count < Self.limit, !consoles.contains(where: { $0.mac == console.mac }) else { return }
        consoles.append(console)
    }

    public mutating func add(_ searcher: Searcher) {
        guard searchers.count < Self.limit, !searchers.contains(where: { $0.mac == searcher.mac }) else { return }
        searchers.append(searcher)
    }
}

