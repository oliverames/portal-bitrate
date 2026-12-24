public enum PS5Event: Equatable, Sendable {
    case bang(version: FieldValue?, keyAccepted: FieldValue?, versionAccepted: FieldValue?)
    case streamInfo
    case connectionQuality(targetBitrate: FieldValue?)
    case disconnect
}

public enum PS5Messages {
    public static func observe(_ data: [UInt8], into events: inout [PS5Event]) {
        guard data.count >= 28, data[0] & 15 == 0, data[13] == 0, data[14] == 1, data[25] == 0 else { return }
        let fields: [UInt128: FieldValue]
        do {
            fields = try Protobuf.fields(Array(data.dropFirst(26)))
        } catch {
            return
        }
        guard case .varint(let kind)? = fields[1] else { return }
        func group(_ number: UInt128) -> [UInt128: FieldValue]? {
            guard case .bytes(let bytes)? = fields[number] else { return nil }
            return try? Protobuf.fields(bytes)
        }
        switch kind {
        case 1:
            guard let inner = group(3) else { return }
            events.append(.bang(version: inner[1], keyAccepted: inner[3], versionAccepted: inner[4]))
        case 13:
            events.append(.streamInfo)
        case 16:
            guard let inner = group(17) else { return }
            events.append(.connectionQuality(targetBitrate: inner[1]))
        case 8:
            events.append(.disconnect)
        default:
            return
        }
    }

    public static func observe(_ data: [UInt8]) -> [PS5Event] {
        var events: [PS5Event] = []
        observe(data, into: &events)
        return events
    }
}

public enum Arp {
    private static func frame(source: MACAddress, destination: [UInt8], operation: UInt16,
                              senderMAC: MACAddress, senderIP: [UInt8], targetMAC: [UInt8], targetIP: [UInt8]) -> [UInt8] {
        destination + source.bytes + [0x08, 0x06,
            0x00, 0x01,
            0x08, 0x00,
            0x06, 0x04,
            UInt8(operation >> 8), UInt8(operation & 0xff)]
            + senderMAC.bytes + senderIP + targetMAC + targetIP
    }

    public static func toPortal(_ state: PeerState, repair: Bool) -> [UInt8] {
        frame(source: state.ownMAC, destination: state.portalMAC.bytes, operation: 2,
              senderMAC: repair ? state.ps5MAC : state.ownMAC, senderIP: state.ps5IP.bytes,
              targetMAC: state.portalMAC.bytes, targetIP: state.portalIP.bytes)
    }

    public static func toPS5(_ state: PeerState, repair: Bool) -> [UInt8] {
        frame(source: state.ownMAC, destination: state.ps5MAC.bytes, operation: 2,
              senderMAC: repair ? state.portalMAC : state.ownMAC, senderIP: state.portalIP.bytes,
              targetMAC: state.ps5MAC.bytes, targetIP: state.ps5IP.bytes)
    }

    public static func whoHas(_ address: IPv4Address, from source: MACAddress, senderIP: IPv4Address?) -> [UInt8] {
        frame(source: source, destination: [UInt8](repeating: 0xff, count: 6), operation: 1,
              senderMAC: source, senderIP: senderIP?.bytes ?? [0, 0, 0, 0], targetMAC: [UInt8](repeating: 0, count: 6), targetIP: address.bytes)
    }

    public static func addresses(in frame: [UInt8]) -> (senderMAC: MACAddress?, senderIP: IPv4Address?, operation: UInt16)? {
        guard frame.count >= 42, frame[12] == 0x08, frame[13] == 0x06 else { return nil }
        let operation = UInt16(frame[20]) << 8 | UInt16(frame[21])
        return (MACAddress(bytes: Array(frame[22..<28])), IPv4Address(bytes: Array(frame[28..<32])), operation)
    }
}
