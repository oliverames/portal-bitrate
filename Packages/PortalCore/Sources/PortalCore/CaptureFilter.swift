public enum CaptureFilter {
    public static func main(_ state: PeerState) -> String {
        let portal = state.portalMAC, own = state.ownMAC, ps5 = state.ps5MAC
        return "(ether src \(portal) and ip and udp dst port \(PacketTransform.discoveryPort)) or "
            + "(ether src \(portal) and ip and src host \(state.portalIP) and ether dst \(own) and dst host \(state.ps5IP)) or "
            + "(ether src \(ps5) and ether dst \(own) and ip and src host \(state.ps5IP) and dst host \(state.portalIP))"
    }

    public static func addressReplies(_ state: PeerState) -> String {
        state.portalIP.isUnspecified
            ? "arp and arp[6:2] = 2 and arp src host \(state.ps5IP)"
            : "arp and arp[6:2] = 2 and (arp src host \(state.ps5IP) or arp src host \(state.portalIP))"
    }

    public static func deviceAnswers(ps5: MACAddress, portal: MACAddress) -> String {
        "(arp and arp[6:2] = 2 and (ether src \(ps5) or ether src \(portal))) or "
            + "(ether src \(ps5) and udp src port \(PacketTransform.discoveryPort))"
    }

    public static let detection = "(udp src port \(PacketTransform.discoveryPort)) or (ether broadcast and udp dst port \(PacketTransform.discoveryPort))"
}
