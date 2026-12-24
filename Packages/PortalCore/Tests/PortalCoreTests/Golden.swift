import Foundation
import Testing
@testable import PortalCore

enum Golden {
    typealias JSON = [String: Any]

    static func load(_ name: String) throws -> JSON {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Golden"),
                               "missing golden file \(name).json")
        return try #require(JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? JSON, "golden file \(name) is not an object")
    }

    static func state(_ golden: JSON) throws -> PeerState {
        let meta = try #require(golden["meta"] as? JSON)
        let state = try #require(meta["state"] as? JSON)
        let config = try #require(state["config"] as? JSON)
        let interface = try #require(config["interface"] as? String)
        let own = try #require(state["own_mac"] as? String)
        let ps5 = try #require(state["ps5_mac"] as? String)
        let portal = try #require(state["portal_mac"] as? String)
        let ps5IP = try #require(config["ps5_ip"] as? String)
        let portalIP = try #require(config["portal_ip"] as? String)
        return try PeerState(interface: interface, ownMAC: #require(MACAddress(own)), ps5MAC: #require(MACAddress(ps5)),
                             portalMAC: #require(MACAddress(portal)), ps5IP: #require(IPv4Address(ps5IP)), portalIP: #require(IPv4Address(portalIP)))
    }

    static func hex(_ value: Any?) -> [UInt8]? {
        (value as? String).flatMap { [UInt8](hex: $0) }
    }

    static func string(_ value: Any?) -> String? {
        value as? String
    }

    static func bool(_ value: Any?) -> Bool? {
        value as? Bool
    }

    static func int(_ value: Any?) -> Int? {
        value as? Int
    }

    static func equal(_ actual: Any, _ expected: Any) -> Bool {
        (actual as AnyObject).isEqual(to: expected)
    }
}

enum GoldenValue: Equatable {
    case string(String)
    case bytes([UInt8])
    case null

    init(_ value: Any) {
        if value is NSNull {
            self = .null
        } else if let hex = (value as? Golden.JSON)?["bytes"] as? String, let bytes = [UInt8](hex: hex) {
            self = .bytes(bytes)
        } else {
            self = .string(value as? String ?? "<unexpected \(value)>")
        }
    }

    var fieldValue: FieldValue? {
        switch self {
        case .null: nil
        case .string(let text): UInt128(text).map { .varint($0) }
        case .bytes(let bytes): .bytes(bytes)
        }
    }

    static func json(_ value: FieldValue?) -> Any {
        switch value {
        case nil: NSNull()
        case .varint(let number)?: number.description
        case .bytes(let bytes)?: ["bytes": bytes.hex]
        }
    }
}

func ps5EventJSON(_ event: PS5Event) -> Golden.JSON {
    switch event {
    case .bang(let version, let key, let accepted):
        ["type": "BANG", "version": GoldenValue.json(version), "key_accepted": GoldenValue.json(key),
         "version_accepted": GoldenValue.json(accepted)]
    case .streamInfo:
        ["type": "STREAMINFO"]
    case .connectionQuality(let target):
        ["type": "CONNECTIONQUALITY", "target_bitrate_raw": GoldenValue.json(target)]
    case .disconnect:
        ["type": "DISCONNECT"]
    }
}
