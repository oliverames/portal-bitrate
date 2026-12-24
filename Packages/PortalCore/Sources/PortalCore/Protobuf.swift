public enum FieldValue: Hashable, Sendable {
    case varint(UInt128)
    case bytes([UInt8])

    public var wide: UInt64? {
        guard case .varint(let value) = self else { return nil }
        return UInt64(exactly: value)
    }
}

public enum ProtobufError: Error, Equatable, Sendable {
    case truncatedVarint
    case oversizedVarint
    case shortVarint
    case badVarint
    case zeroField
    case truncatedField
    case unsupportedWireType
    case duplicateField

    public var pythonText: String {
        switch self {
        case .truncatedVarint: "truncated varint"
        case .oversizedVarint: "oversized varint"
        case .shortVarint: "short varint"
        case .badVarint: "bad varint"
        case .zeroField: "zero field"
        case .truncatedField: "truncated field"
        case .unsupportedWireType: "unsupported wire type"
        case .duplicateField: "duplicate field"
        }
    }
}

public enum Protobuf {
    public static func readVarint(_ data: [UInt8], from position: Int) throws -> (value: UInt128, end: Int) {
        var value: UInt128 = 0
        var position = position
        for shift in stride(from: 0, to: 70, by: 7) {
            guard position < data.count else { throw ProtobufError.shortVarint }
            let byte = data[position]
            position += 1
            value |= UInt128(byte & 127) << shift
            if byte < 128 { return (value, position) }
        }
        throw ProtobufError.badVarint
    }

    public static func fields(_ data: [UInt8]) throws -> [UInt128: FieldValue] {
        func varint(_ start: Int) throws -> (UInt128, Int) {
            var value: UInt128 = 0
            var position = start
            for shift in stride(from: 0, to: 70, by: 7) {
                guard position < data.count else { throw ProtobufError.truncatedVarint }
                let byte = data[position]
                position += 1
                value |= UInt128(byte & 127) << shift
                if byte < 128 { return (value, position) }
            }
            throw ProtobufError.oversizedVarint
        }

        var result: [UInt128: FieldValue] = [:]
        var position = 0
        while position < data.count {
            let (tag, afterTag) = try varint(position)
            position = afterTag
            let field = tag >> 3
            let wire = tag & 7
            guard field != 0 else { throw ProtobufError.zeroField }
            let value: FieldValue
            switch wire {
            case 0:
                let (number, end) = try varint(position)
                value = .varint(number)
                position = end
            case 1, 2, 5:
                let size: UInt128
                if wire == 2 {
                    let (declared, end) = try varint(position)
                    size = declared
                    position = end
                } else {
                    size = wire == 1 ? 8 : 4
                }
                guard size <= UInt128(data.count - position) else { throw ProtobufError.truncatedField }
                let length = Int(size)
                value = .bytes(Array(data[position..<position + length]))
                position += length
            default:
                throw ProtobufError.unsupportedWireType
            }
            guard result[field] == nil else { throw ProtobufError.duplicateField }
            result[field] = value
        }
        return result
    }
}
