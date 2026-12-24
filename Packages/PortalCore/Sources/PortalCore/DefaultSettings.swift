import Foundation

extension RelaySettings {
    public static let defaults = RelaySettings(
        enabled: true,
        profile: .recommended,
        confirm: true,
        ps5IP: "",
        ps5MAC: "",
        portalIP: "",
        portalMAC: "",
        adapterMAC: ""
    )

    public static let setupMessage = "Looking for your PS5 and Portal. Turn on the PS5, then start a connection on the Portal."
}
