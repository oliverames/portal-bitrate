public struct StartupEdit: Sendable {
    public var offset: Int
    public var delta: [UInt8]

    public init(delta: [UInt8], offset: Int = 334) {
        self.delta = delta
        self.offset = offset
    }

    /// Upstream edits only an exactly-2296-byte field, but this size moves with network values after the
    /// bitrate, so accept 2280...2312; the bitrate offset itself does not move.
    public static let fieldSizes: ClosedRange<Int> = 2280...2312

    public func apply(to data: inout [UInt8]) -> Bool {
        guard let field = Self.settingsField(in: data), Self.fieldSizes.contains(field.size) else { return false }
        return editCiphertext(&data, field: field.content)
    }

    public static func settingsFieldSize(in data: [UInt8]) -> Int? {
        settingsField(in: data)?.size
    }

    private static func settingsField(in data: [UInt8]) -> (size: Int, content: Int)? {
        let count = data.count
        guard count >= 32, data[0] == 0, data[13] == 0, data[14] == 0 || data[14] == 1 else { return nil }
        guard data[5] == 0, data[6] == 0, data[7] == 0, data[8] == 0,
              data[21] == 0, data[22] == 0, data[23] == 0, data[24] == 0, data[25] == 0,
              data[26] == 0x08, data[27] == 0, data[28] == 0x12 else { return nil }
        guard count == (Int(data[15]) << 8 | Int(data[16])) + 13 else { return nil }

        do {
            let (_, afterOuter) = try Protobuf.readVarint(data, from: 29)
            let (tag, afterTag) = try Protobuf.readVarint(data, from: afterOuter)
            let (version, start) = try Protobuf.readVarint(data, from: afterTag)
            guard tag == 8, version == 20 else { return nil }
            var position = start
            while position < count {
                let (tag, afterTag) = try Protobuf.readVarint(data, from: position)
                guard tag & 7 == 2 else { return nil }
                let (size, content) = try Protobuf.readVarint(data, from: afterTag)
                if tag >> 3 == 3 {
                    guard size <= UInt128(Int.max) else { return nil }
                    return (Int(size), content)
                }
                position = size >= UInt128(count - content) ? count : content + Int(size)
            }
        } catch {
        }
        return nil
    }

    private func editCiphertext(_ data: inout [UInt8], field content: Int) -> Bool {
        let count = data.count
        let low = offset / 3 * 3
        let start = content + low / 3 * 4
        let end = content + (offset + delta.count + 2) / 3 * 4
        guard end <= count else { return false }
        guard var raw = try? Self.decodeBase64(Array(data[start..<end])) else { return false }
        guard offset - low + delta.count <= raw.count else { return false }
        for (index, byte) in delta.enumerated() {
            raw[offset - low + index] ^= byte
        }
        data.replaceSubrange(start..<end, with: Self.encodeBase64(raw))
        return true
    }

    // Kept explicit so tests can pin upstream's slice arithmetic: base64 groups are 3 bytes per 4 chars,
    // widened to whole groups, with the end covering the delta's last byte plus one, as upstream does.
    static func sliceBounds(field content: Int, offset: Int, deltaCount: Int) -> (start: Int, end: Int) {
        let low = offset / 3 * 3
        return (content + low / 3 * 4, content + (offset + deltaCount + 2) / 3 * 4)
    }

    public static func encodeBase64(_ raw: [UInt8]) -> [UInt8] {
        let alphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var out: [UInt8] = []
        out.reserveCapacity((raw.count + 2) / 3 * 4)
        var index = 0
        while index < raw.count {
            let byte0 = raw[index]
            let byte1 = index + 1 < raw.count ? raw[index + 1] : 0
            let byte2 = index + 2 < raw.count ? raw[index + 2] : 0
            out.append(alphabet[Int(byte0 >> 2)])
            out.append(alphabet[Int(byte0 & 3) << 4 | Int(byte1 >> 4)])
            out.append(index + 1 < raw.count ? alphabet[Int(byte1 & 15) << 2 | Int(byte2 >> 6)] : 0x3d)
            out.append(index + 2 < raw.count ? alphabet[Int(byte2 & 63)] : 0x3d)
            index += 3
        }
        return out
    }

    /// Python's strict base64 (`b64decode(validate=True)`): standard alphabet only, `=` only at the very
    /// end, and a padded character's low bits are ignored, as Python ignores them.
    public static func decodeBase64(_ text: [UInt8]) throws -> [UInt8] {
        func value(_ byte: UInt8) throws -> UInt8 {
            switch byte {
            case 0x41...0x5a: return byte - 0x41
            case 0x61...0x7a: return byte - 0x61 + 26
            case 0x30...0x39: return byte - 0x30 + 52
            case 0x2b: return 62
            case 0x2f: return 63
            default: throw InvalidBase64()
            }
        }
        precondition(text.count % 4 == 0, "the edit always reads whole base64 groups")
        var out: [UInt8] = []
        out.reserveCapacity(text.count / 4 * 3)
        var index = 0
        while index < text.count {
            let first = try value(text[index])
            let second = try value(text[index + 1])
            let padded = text[index + 2] == 0x3d || text[index + 3] == 0x3d
            if padded {
                guard text[index + 3] == 0x3d, index + 4 == text.count else { throw InvalidBase64() }
                out.append(first << 2 | second >> 4)
                if text[index + 2] != 0x3d {
                    let third = try value(text[index + 2])
                    out.append(second << 4 | third >> 2)
                }
                break
            }
            let third = try value(text[index + 2])
            let fourth = try value(text[index + 3])
            out.append(first << 2 | second >> 4)
            out.append(second << 4 | third >> 2)
            out.append(third << 6 | fourth)
            index += 4
        }
        return out
    }
}

public struct InvalidBase64: Error {}

public func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
    var sum: UInt64 = 0
    var index = 0
    while index < bytes.count {
        let low = index + 1 < bytes.count ? bytes[index + 1] : 0
        sum += UInt64(bytes[index]) << 8 | UInt64(low)
        index += 2
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16)
    }
    return ~UInt16(sum)
}
