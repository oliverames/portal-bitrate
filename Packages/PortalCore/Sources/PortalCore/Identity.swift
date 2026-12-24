public enum PortalBitrate {
    public static let appIdentifier = "com.oliverames.PortalBitrate"
    public static let relayLabel = "com.oliverames.PortalBitrate.relay"
    public static let relayPlist = "com.oliverames.PortalBitrate.relay.plist"
    public static let teamIdentifier = "84M4ZF255G"

    public static let legacyLabel = "com.oliverames.portal-bitrate"
    public static let legacyHelperLabel = "com.oliverames.PortalBitrate.helper"
    public static let legacyFolder = "/Library/PortalBitrateAuto"
    public static let legacyPublicStatus = "/Library/Logs/PortalBitrate/status.json"

    public static let statusNotification = "com.oliverames.PortalBitrate.statusChanged"

    public static func requirement(for identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }
}
