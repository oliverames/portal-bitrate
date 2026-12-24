import Foundation
import PortalCore
import SystemConfiguration

public struct InterfaceAddress: Hashable, Sendable, Codable {
    public var address: IPv4Address
    public var netmask: IPv4Address
    public init(address: IPv4Address, netmask: IPv4Address) {
        self.address = address
        self.netmask = netmask
    }

    /// Whether this is the subnet's own address or its broadcast address. Subnets of one or two addresses have neither.
    func reserves(_ ip: IPv4Address) -> Bool {
        func number(_ address: IPv4Address) -> UInt32 { address.bytes.reduce(0) { $0 << 8 | UInt32($1) } }
        let hosts = ~number(netmask)
        guard hosts > 1, (number(ip) ^ number(address)) & ~hosts == 0 else { return false }
        return number(ip) & hosts == 0 || number(ip) & hosts == hosts
    }
}

public struct WiredAdapter: Sendable, Equatable, Identifiable {
    public var id: String { mac.description }
    public var name: String
    public var displayName: String
    public var mac: MACAddress
    public var addresses: [InterfaceAddress]
    public var isWireless = false

    public var ipv4: IPv4Address? { addresses.first?.address }

    public var label: String { "\(displayName) (\(name), \(mac))" }

    public init(name: String, displayName: String, mac: MACAddress, addresses: [InterfaceAddress], isWireless: Bool = false) {
        self.name = name
        self.displayName = displayName
        self.mac = mac
        self.addresses = addresses
        self.isWireless = isWireless
    }

    public func reaches(_ ip: IPv4Address) -> Bool {
        addresses.contains { pair in
            ip.bytes.enumerated().allSatisfy { index, byte in
                byte & pair.netmask.bytes[index] == pair.address.bytes[index] & pair.netmask.bytes[index]
            }
        }
    }

    /// Whether another device on this connection can have the address.
    public func canReachDevice(at ip: IPv4Address) -> Bool {
        ip.isUnicast && reaches(ip) && !addresses.contains { $0.address == ip || $0.reserves(ip) }
    }
}

public protocol NetworkEnvironment: Sendable {
    func wiredAdapters() -> [WiredAdapter]
    func wifiAdapter() -> WiredAdapter?
    func forwardingEnabled() -> Bool
}

extension NetworkEnvironment {
    public func wifiAdapter() -> WiredAdapter? { nil }

    public func candidates(preferred: MACAddress?) -> [WiredAdapter] {
        let wired = wiredAdapters().filter { !$0.addresses.isEmpty }
            .sorted { ($0.mac == preferred ? 0 : 1, $0.name) < ($1.mac == preferred ? 0 : 1, $1.name) }
        return wired + [wifiAdapter()].compactMap { $0 }.filter { !$0.addresses.isEmpty }
    }

    public func wiredProblem(mac: MACAddress) -> String? {
        guard let adapter = try? wiredAdapter(mac: mac) else { return "The wired adapter \(mac) is not connected." }
        return adapter.addresses.isEmpty ? "The wired adapter \(adapter.displayName) has no IPv4 address." : nil
    }

    public func wiredAdapter(mac: MACAddress) throws -> WiredAdapter {
        guard let adapter = wiredAdapters().first(where: { $0.mac == mac }) else {
            throw NetworkProblem("The wired adapter \(mac) is not connected.")
        }
        return adapter
    }

    public func problem(for state: PeerState) -> String? {
        if forwardingEnabled() {
            return "IPv4 forwarding is on for this Mac. The relay must be the only thing moving packets."
        }
        guard let adapter = (wiredAdapters() + [wifiAdapter()].compactMap { $0 }).first(where: { $0.name == state.interface }) else {
            return "The connection \(state.interface) is gone."
        }
        guard !adapter.addresses.isEmpty else {
            return "\(adapter.displayName) has no IPv4 address."
        }
        for (device, ip) in [("The PS5", state.ps5IP), ("The Portal", state.portalIP)] where !ip.isUnspecified {
            if !adapter.reaches(ip) {
                return "\(device) (\(ip)) is not on the \(adapter.displayName)'s network."
            }
        }
        return nil
    }
}

public struct NetworkProblem: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ text: String) { description = text }
}

public struct SystemConfigurationEnvironment: NetworkEnvironment {
    public init() {}

    public func wiredAdapters() -> [WiredAdapter] {
        var addresses = ipv4Addresses()
        var adapters: [WiredAdapter] = []
        for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            let type = SCNetworkInterfaceGetInterfaceType(interface) as String?
            guard let type, !Self.isWireless(type),
                  let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let text = SCNetworkInterfaceGetHardwareAddressString(interface) as String?,
                  let mac = MACAddress(text), !mac.isZero else { continue }
            let own = addresses.removeValue(forKey: name) ?? []
            let displayName = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? name
            adapters.append(WiredAdapter(name: name, displayName: displayName, mac: mac, addresses: own))
        }
        return adapters.sorted { $0.name < $1.name }
    }

    public func wifiAdapter() -> WiredAdapter? {
        for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard SCNetworkInterfaceGetInterfaceType(interface) as String? == (kSCNetworkInterfaceTypeIEEE80211 as String),
                  let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let addresses = ipv4Addresses()[name], !addresses.isEmpty,
                  let mac = liveHardwareAddresses()[name] ?? (SCNetworkInterfaceGetHardwareAddressString(interface) as String?).flatMap(MACAddress.init),
                  !mac.isZero else { continue }
            return WiredAdapter(name: name, displayName: "Wi-Fi", mac: mac, addresses: addresses, isWireless: true)
        }
        return nil
    }

    func liveHardwareAddresses() -> [String: MACAddress] {
        var result: [String: MACAddress] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [:] }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let socket = item.pointee.ifa_addr, socket.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let bytes: [UInt8] = socket.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link in
                let length = Int(link.pointee.sdl_alen), offset = Int(link.pointee.sdl_nlen)
                guard length == 6 else { return [] }
                return withUnsafeBytes(of: link.pointee.sdl_data) { Array($0.dropFirst(offset).prefix(6)) }
            }
            if bytes.count == 6, let mac = MACAddress(bytes.map { String(format: "%02x", $0) }.joined(separator: ":")) {
                result[String(cString: item.pointee.ifa_name)] = mac
            }
        }
        return result
    }

    static func isWireless(_ type: String) -> Bool {
        type == (kSCNetworkInterfaceTypeIEEE80211 as String) || type == "Bridge" || type == "Loopback"
    }

    func ipv4Addresses() -> [String: [InterfaceAddress]] {
        var result: [String: [InterfaceAddress]] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [:] }
        defer { freeifaddrs(list) }
        func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?) -> IPv4Address? {
            guard let pointer else { return nil }
            let sin = pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            return withUnsafeBytes(of: sin.sin_addr) { IPv4Address(bytes: Array($0.prefix(4))) }
        }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard let socket = interface.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET),
                  let address = ipv4(socket), let netmask = ipv4(interface.ifa_netmask) else { continue }
            result[String(cString: interface.ifa_name), default: []].append(InterfaceAddress(address: address, netmask: netmask))
        }
        return result
    }

    public func forwardingEnabled() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("net.inet.ip.forwarding", &value, &size, nil, 0) == 0 else { return true }
        return value != 0
    }
}
