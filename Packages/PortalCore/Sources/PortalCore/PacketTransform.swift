public enum Direction: String, Sendable, Codable {
    case out
    case `in`
}

public struct Transformed: Sendable, Equatable {
    public var outbound: [UInt8]
    public var payload: [UInt8]?
    public var direction: Direction
    public var changed: Bool
}

public enum PacketTransform {
    public static let sessionPort: UInt16 = 9296
    public static let discoveryPort: UInt16 = 9302

    public static func transform(frame: [UInt8], state: PeerState, active: Bool, edit: StartupEdit) -> Transformed? {
        guard frame.count >= 34, frame.prefix(6).elementsEqual(state.ownMAC.bytes),
              frame[12] == 0x08, frame[13] == 0x00 else { return nil }
        var ip = Array(frame.dropFirst(14))
        let headerLength = Int(ip[0] & 15) * 4
        let total = Int(ip[2]) << 8 | Int(ip[3])
        guard ip[0] >> 4 == 4, headerLength >= 20, total >= headerLength, ip.count >= total else { return nil }
        let source = Array(ip[12..<16])
        let destination = Array(ip[16..<20])
        let target: [UInt8]
        let direction: Direction
        if source == state.portalIP.bytes, destination == state.ps5IP.bytes {
            target = state.ps5MAC.bytes
            direction = .out
        } else if source == state.ps5IP.bytes, destination == state.portalIP.bytes {
            target = state.portalMAC.bytes
            direction = .in
        } else {
            return nil
        }

        var payload: [UInt8]? = nil
        var changed = false
        let fragmentOffset = (Int(ip[6]) << 8 | Int(ip[7])) & 0x3fff
        if ip[9] == 17, fragmentOffset == 0, total >= headerLength + 8 {
            var udp = Array(ip[headerLength..<total])
            let sourcePort = Int(udp[0]) << 8 | Int(udp[1])
            let destinationPort = Int(udp[2]) << 8 | Int(udp[3])
            let length = Int(udp[4]) << 8 | Int(udp[5])
            if 8 <= length, length <= udp.count, sourcePort == Int(sessionPort) || destinationPort == Int(sessionPort) {
                payload = Array(udp[8..<length])
                if active, direction == .out, let request = payload {
                    var edited = request
                    changed = edit.apply(to: &edited)
                    if changed {
                        // The payload keeps its length, so only the UDP checksum changes; zero it, then fill it in.
                        udp[6] = 0
                        udp[7] = 0
                        udp.replaceSubrange(8..., with: edited)
                        let pseudoHeader = Array(ip[12..<20]) + [0, 0x11, UInt8(length >> 8), UInt8(length & 0xff)]
                        let sum = internetChecksum(pseudoHeader + udp)
                        let checksum: UInt16 = sum == 0 ? 0xffff : sum
                        udp[6] = UInt8(checksum >> 8)
                        udp[7] = UInt8(checksum & 0xff)
                        ip = Array(ip[..<headerLength]) + udp
                    }
                }
            }
        }
        let outbound = target + state.ownMAC.bytes + [frame[12], frame[13]] + ip
        return Transformed(outbound: outbound, payload: payload, direction: direction, changed: changed)
    }

    public static func outbound(frame: [UInt8], state: PeerState, active: Bool, edit: StartupEdit) -> Transformed? {
        guard frame.count >= 34, frame[6..<12].elementsEqual(state.portalMAC.bytes) else { return nil }
        guard let result = transform(frame: frame, state: state, active: active, edit: edit), result.direction == .out else { return nil }
        return result
    }

    public static func isSearch(frame: [UInt8], state: PeerState) -> Bool {
        guard frame.count >= 42, frame.prefix(6).allSatisfy({ $0 == 0xff }), frame[12] == 0x08, frame[13] == 0x00,
              frame[6..<12].elementsEqual(state.portalMAC.bytes) else { return false }
        let ip = Array(frame.dropFirst(14))
        let headerLength = Int(ip[0] & 15) * 4
        guard ip[0] >> 4 == 4, headerLength >= 20, ip[9] == 17 else { return false }
        let udp = Array(ip.dropFirst(headerLength))
        guard udp.count >= 12 else { return false }
        return (Int(udp[2]) << 8 | Int(udp[3])) == Int(discoveryPort) && udp[8..<12].elementsEqual("SRCH".utf8)
    }

    public static func searchSource(frame: [UInt8]) -> IPv4Address? {
        guard frame.count >= 34 else { return nil }
        return IPv4Address(bytes: Array(frame[26..<30]))
    }
}
