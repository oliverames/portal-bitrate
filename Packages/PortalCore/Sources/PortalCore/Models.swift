// XOR keys found by trial upstream; the plaintext they change is `25000` (kbps).
public enum BitrateProfile: String, CaseIterable, Codable, Sendable {
    case mbps35 = "35"
    case mbps45 = "45"
    case mbps55 = "55"
    case mbps65 = "65"
    case mbps100 = "100"
    case mbps200 = "200"

    public static let recommended: BitrateProfile = .mbps65

    public var megabits: Int {
        switch self {
        case .mbps35: 35
        case .mbps45: 45
        case .mbps55: 55
        case .mbps65: 65
        case .mbps100: 100
        case .mbps200: 200
        }
    }

    public var isExperimental: Bool { self == .mbps200 }

    public var delta: [UInt8] {
        switch self {
        // "2" (0x32) XOR the key gives "3" (0x33), "4" (0x34), "5" (0x35) and "6" (0x36).
        case .mbps35: [0x01]
        case .mbps45: [0x06]
        case .mbps55: [0x07]
        case .mbps65: [0x04]
        case .mbps100: [0x03, 0x50, 0x1b, 0x00, 0x05]
        case .mbps200: [0x00, 0x50, 0x1b, 0x00, 0x05]
        }
    }

    public var edit: StartupEdit { StartupEdit(delta: delta) }

    public func accepts(targetMbps: Double, stockMbps: Double = 25, boostedMbps: Double = 40) -> Bool {
        targetMbps >= min(boostedMbps, (stockMbps + Double(megabits)) / 2)
    }
}

public struct RelaySettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var profile: BitrateProfile
    public var confirm: Bool
    public var ps5IP: String
    public var ps5MAC: String
    public var portalIP: String
    public var portalMAC: String
    public var adapterMAC: String
    public var keepAwake: Bool?

    public init(enabled: Bool = true, profile: BitrateProfile = .recommended, confirm: Bool = true,
                ps5IP: String = "", ps5MAC: String = "", portalIP: String = "", portalMAC: String = "", adapterMAC: String = "",
                keepAwake: Bool? = nil) {
        self.enabled = enabled
        self.profile = profile
        self.confirm = confirm
        self.ps5IP = ps5IP
        self.ps5MAC = ps5MAC
        self.portalIP = portalIP
        self.portalMAC = portalMAC
        self.adapterMAC = adapterMAC
        self.keepAwake = keepAwake
    }

    public var holdsMacAwake: Bool { enabled && keepAwake == true }

    public var problem: String? {
        func unicast(_ text: String, _ name: String) -> String? {
            guard !text.isEmpty else { return nil }
            guard let address = IPv4Address(text) else { return "\(name) is not an IPv4 address." }
            return address.isUnicast ? nil : "\(name) must be a unicast address."
        }
        func device(_ text: String, _ name: String) -> String? {
            MACAddress.device(text) == nil ? "\(name) is not a hardware address like 00:11:22:33:44:55." : nil
        }
        if let problem = device(ps5MAC, "PS5 hardware address") ?? device(portalMAC, "Portal hardware address") {
            return problem
        }
        if !adapterMAC.isEmpty, let problem = device(adapterMAC, "Preferred wired adapter") { return problem }
        if let problem = unicast(ps5IP, "PS5 IP address") ?? unicast(portalIP, "Portal IP address") { return problem }
        if !ps5IP.isEmpty, ps5IP == portalIP { return "The PS5 and Portal need different addresses." }
        let addresses = [ps5MAC, portalMAC, adapterMAC].filter { !$0.isEmpty }.map { $0.lowercased() }
        guard Set(addresses).count == addresses.count else { return "The PS5, the Portal and this Mac's adapter need different hardware addresses." }
        return nil
    }

    /// The IP addresses are hints the relay keeps current, so one that can't be right is dropped rather than refused.
    /// Of two equal addresses the PS5's stays: it is confirmed on every start, the Portal's only when the Portal is awake.
    public var withoutUnusableAddresses: RelaySettings {
        var copy = self
        let ps5 = IPv4Address(ps5IP), portal = IPv4Address(portalIP)
        if ps5?.isUnicast != true { copy.ps5IP = "" }
        if portal?.isUnicast != true || portal == ps5 { copy.portalIP = "" }
        return copy
    }

    public func peerState(interface: String, ownMAC: MACAddress) -> PeerState? {
        guard let ps5IP = IPv4Address(self.ps5IP), let portalIP = IPv4Address(self.portalIP),
              let ps5MAC = MACAddress(self.ps5MAC), let portalMAC = MACAddress(self.portalMAC) else { return nil }
        return PeerState(interface: interface, ownMAC: ownMAC, ps5MAC: ps5MAC, portalMAC: portalMAC, ps5IP: ps5IP, portalIP: portalIP)
    }

    public var normalized: RelaySettings {
        var copy = self
        copy.ps5IP = IPv4Address(ps5IP)?.description ?? ps5IP
        copy.portalIP = IPv4Address(portalIP)?.description ?? portalIP
        copy.ps5MAC = MACAddress(ps5MAC)?.description ?? ps5MAC
        copy.portalMAC = MACAddress(portalMAC)?.description ?? portalMAC
        copy.adapterMAC = MACAddress(adapterMAC)?.description ?? adapterMAC
        return copy
    }
}
