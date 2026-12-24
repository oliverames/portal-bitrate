import Foundation
import PortalCore

public struct Located: Equatable, Sendable {
    public var ps5: IPv4Address?
    public var portal: IPv4Address?
    public var ps5Name: String?
    public init(ps5: IPv4Address? = nil, portal: IPv4Address? = nil, ps5Name: String? = nil) {
        self.ps5 = ps5
        self.portal = portal
        self.ps5Name = ps5Name
    }

    func usable(on adapter: WiredAdapter) -> Located {
        guard let ps5, adapter.canReachDevice(at: ps5) else { return Located() }
        return Located(ps5: ps5, portal: portal.flatMap { adapter.canReachDevice(at: $0) && $0 != ps5 ? $0 : nil }, ps5Name: ps5Name)
    }
}

public protocol DeviceLocator: Sendable {
    func locate(ps5: MACAddress, portal: MACAddress, on adapter: WiredAdapter, hints: [IPv4Address],
                completion: @escaping @Sendable (Located) -> Void)
    func detect(on adapters: [WiredAdapter], seconds: TimeInterval, completion: @escaping @Sendable (Detection) -> Void)
}

public final class NetworkLocator: DeviceLocator, @unchecked Sendable {
    private let transport: any PacketTransport
    private let timeline: any Timeline
    public var listen: TimeInterval = 1.5
    public static let largestSweep = 1024

    public init(transport: any PacketTransport, timeline: any Timeline) {
        self.transport = transport
        self.timeline = timeline
    }

    public static func sweep(_ adapter: WiredAdapter, hints: [IPv4Address]) -> [IPv4Address] {
        var result = hints.filter { adapter.reaches($0) }
        var seen = Set(result)
        for pair in adapter.addresses {
            let mask = pair.netmask.bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var base = pair.address.bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & mask
            var size = Int(~mask) + 1
            if size > largestSweep {
                base = pair.address.bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0xffff_ff00
                size = 256
            }
            guard size > 2 else { continue }
            for offset in 1..<(size - 1) {
                let value = base + UInt32(offset)
                let ip = IPv4Address(bytes: [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])!
                if ip != pair.address, seen.insert(ip).inserted { result.append(ip) }
            }
        }
        return result
    }

    public func locate(ps5: MACAddress, portal: MACAddress, on adapter: WiredAdapter, hints: [IPv4Address],
                       completion: @escaping @Sendable (Located) -> Void) {
        let found = Box(Located())
        let handle: any CaptureHandle
        do {
            handle = try transport.open(interface: adapter.name, filter: CaptureFilter.deviceAnswers(ps5: ps5, portal: portal))
        } catch {
            timeline.schedule(after: 0) { completion(Located()) }
            return
        }
        handle.onPacket = { frame, _ in
            if let console = Discovery.console(in: frame), console.mac == ps5, adapter.canReachDevice(at: console.ip) {
                found.value.ps5 = console.ip
                found.value.ps5Name = console.name
            } else if let reply = Arp.addresses(in: frame), reply.operation == 2, let ip = reply.senderIP, let mac = reply.senderMAC,
                      adapter.canReachDevice(at: ip) {
                if mac == ps5, found.value.ps5 == nil { found.value.ps5 = ip }
                if mac == portal { found.value.portal = ip }
            }
        }
        let own = adapter.ipv4
        let targets = Self.sweep(adapter, hints: hints)
        for round in 0..<2 {
            timeline.schedule(after: Double(round) * 0.5) {
                if let own { try? handle.send(Discovery.queryFrame(from: adapter.mac, ip: own)) }
                for ip in targets { try? handle.send(Arp.whoHas(ip, from: adapter.mac, senderIP: own)) }
            }
        }
        timeline.schedule(after: listen) {
            handle.close()
            completion(found.value)
        }
    }

    public func detect(on adapters: [WiredAdapter], seconds: TimeInterval, completion: @escaping @Sendable (Detection) -> Void) {
        let result = Box(Detection())
        let finished = Box(false)
        let known = Box(0)
        let handles = Box([any CaptureHandle]())
        let own = Set(adapters.map(\.mac))
        let finish: @Sendable () -> Void = {
            guard !finished.value else { return }
            finished.value = true
            handles.value.forEach { $0.close() }
            completion(result.value)
        }
        for adapter in adapters {
            guard let handle = try? transport.open(interface: adapter.name, filter: CaptureFilter.detection) else { continue }
            handle.onPacket = { [timeline] frame, _ in
                if let console = Discovery.console(in: frame) {
                    if !own.contains(console.mac) { result.value.add(console) }
                } else if let searcher = Discovery.searcher(in: frame), !own.contains(searcher.mac) {
                    result.value.add(.init(mac: searcher.mac, ip: searcher.ip, interface: adapter.name))
                }
                // Only a new device starts the wait over, so repeats add no timers and Detection's limit bounds them.
                let count = result.value.consoles.count + result.value.searchers.count
                if count != known.value, !result.value.consoles.isEmpty, !result.value.searchers.isEmpty {
                    known.value = count
                    timeline.schedule(after: 0.5) { if known.value == count { finish() } }
                }
            }
            handles.value.append(handle)
            if let ip = adapter.ipv4 {
                for delay in stride(from: 0.0, to: seconds, by: 5) {
                    timeline.schedule(after: delay) { try? handle.send(Discovery.queryFrame(from: adapter.mac, ip: ip)) }
                }
            }
        }
        timeline.schedule(after: seconds, finish)
    }
}

final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
