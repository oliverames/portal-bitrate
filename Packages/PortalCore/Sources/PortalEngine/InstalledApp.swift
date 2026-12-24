import Foundation

/// The app a relay was launched from. The place is fixed at launch, because the running file's own path follows the old
/// bundle when that is moved aside for a new one.
public struct InstalledApp: Sendable {
    public let infoURL: URL
    public let launchedBuild: String?

    public init(executable: URL) {
        infoURL = executable.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        launchedBuild = Self.build(at: infoURL)
    }

    /// The build now installed there, when it is another one. An app that is missing for a moment is not an update.
    public var updatedBuild: String? {
        guard let launchedBuild, let current = Self.build(at: infoURL), current != launchedBuild else { return nil }
        return current
    }

    /// Whether leaving makes room for another build. While the launched one is still installed, launchd would only
    /// start the same relay again.
    public var isReplaced: Bool {
        launchedBuild != nil && Self.build(at: infoURL) != launchedBuild
    }

    private static func build(at url: URL) -> String? {
        (NSDictionary(contentsOf: url) as? [String: Any])?["CFBundleVersion"] as? String
    }
}
