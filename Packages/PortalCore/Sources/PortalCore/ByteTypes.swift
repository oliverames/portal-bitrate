import Foundation

public struct MACAddress: Hashable, Sendable, CustomStringConvertible, Codable {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    public init?(_ text: String) {
        let parts = text.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count == 2, let value = UInt8(part, radix: 16) else { return nil }
            bytes.append(value)
        }
        self.bytes = bytes
    }

    public static func device(_ text: String) -> MACAddress? {
        guard let address = MACAddress(text), address.isUnicast, !address.isZero else { return nil }
        return address
    }

    public var isUnicast: Bool { bytes[0] & 0x01 == 0 }
    public var isSonyInteractive: Bool { Self.sonyInteractive.contains(String(description.prefix(8))) }

    static let sonyInteractive: Set<String> = [
        "00:04:1f",
        "00:13:15",
        "00:15:c1",
        "00:19:c5",
        "00:1d:0d",
        "00:1f:a7",
        "00:24:8d",
        "00:d9:d1",
        "00:e4:21",
        "04:f7:78",
        "0c:70:43",
        "0c:fe:45",
        "28:0d:fc",
        "28:40:dd",
        "2c:9e:00",
        "2c:cc:44",
        "50:b0:3b",
        "54:e6:fd",
        "5c:84:3c",
        "5c:96:66",
        "68:28:6c",
        "70:66:2a",
        "70:9e:29",
        "78:c8:81",
        "78:e0:4d",
        "84:e6:57",
        "90:47:48",
        "98:fa:2e",
        "9c:37:cb",
        "a8:e3:ee",
        "b4:0a:d8",
        "b4:1f:4d",
        "bc:33:29",
        "bc:60:a7",
        "c0:15:1b",
        "c8:4a:a0",
        "c8:63:f1",
        "d4:f7:d5",
        "e8:6e:3a",
        "ec:74:8c",
        "f4:64:12",
        "f8:46:1c",
        "f8:d0:ac",
        "fc:0f:e6",
        "fc:ca:40",
    ]

    public var isLocallyAdministered: Bool { bytes[0] & 0x02 != 0 }
    public var isZero: Bool { bytes.allSatisfy { $0 == 0 } }

    public var description: String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

public struct IPv4Address: Hashable, Sendable, CustomStringConvertible, Codable {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 else { return nil }
        self.bytes = bytes
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.hasPrefix("0")), let value = Int(part), value <= 255 else { return nil }
            bytes.append(UInt8(value))
        }
        self.bytes = bytes
    }

    public var isUnicast: Bool {
        let first = bytes[0]
        if first >= 224 { return false }
        if first == 127 { return false }
        return !bytes.allSatisfy { $0 == 0 }
    }

    public static let unspecified = IPv4Address(bytes: [0, 0, 0, 0])!
    public var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }

    public var description: String { bytes.map(String.init).joined(separator: ".") }
}

public struct PeerState: Hashable, Sendable, Codable {
    public var interface: String
    public var ownMAC: MACAddress
    public var ps5MAC: MACAddress
    public var portalMAC: MACAddress
    public var ps5IP: IPv4Address
    public var portalIP: IPv4Address

    public init(interface: String, ownMAC: MACAddress, ps5MAC: MACAddress, portalMAC: MACAddress, ps5IP: IPv4Address, portalIP: IPv4Address) {
        self.interface = interface
        self.ownMAC = ownMAC
        self.ps5MAC = ps5MAC
        self.portalMAC = portalMAC
        self.ps5IP = ps5IP
        self.portalIP = portalIP
    }
}

extension Array where Element == UInt8 {
    public var hex: String { map { String(format: "%02x", $0) }.joined() }

    public init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let value = UInt8(hex[index..<hex.index(index, offsetBy: 2)], radix: 16) else { return nil }
            bytes.append(value)
            index = hex.index(index, offsetBy: 2)
        }
        self = bytes
    }
}
