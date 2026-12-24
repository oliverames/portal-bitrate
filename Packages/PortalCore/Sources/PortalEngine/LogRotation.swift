import Foundation

// launchd holds the relay log open in append mode for stdout and stderr, so rotation copies it aside
// and empties it in place rather than renaming it: a renamed file would keep receiving launchd's writes,
// and append mode writes at the new end, so truncating leaves no gap.
public enum LogRotation {
    public static let limit = 5_000_000

    @discardableResult
    public static func rotateIfNeeded(_ url: URL, limit: Int = limit) -> Bool {
        let manager = FileManager.default
        guard let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit else { return false }
        let older = URL(fileURLWithPath: url.path + ".1")
        try? manager.removeItem(at: older)
        guard (try? manager.copyItem(at: url, to: older)) != nil, let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.truncate(atOffset: 0)) != nil
    }
}
