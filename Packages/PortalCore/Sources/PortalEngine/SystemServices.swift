import Foundation
import PortalCore

public protocol LaunchdControl: Sendable {
    func isLoaded(_ label: String) -> Bool
    func isDisabled(_ label: String) -> Bool
    @discardableResult func run(_ arguments: [String]) throws -> String
}

public struct LaunchdError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ text: String) { description = text }
}

public struct ProcessLaunchd: LaunchdControl {
    private let path: String

    public init(path: String = "/bin/launchctl") {
        self.path = path
    }

    public func isLoaded(_ label: String) -> Bool {
        (try? run(["print", "system/\(label)"])) != nil
    }

    public func isDisabled(_ label: String) -> Bool {
        guard let output = try? run(["print-disabled", "system"]) else { return false }
        return output.split(separator: "\n").contains { line in
            line.contains("\"\(label)\"") && line.contains("disabled")
        }
    }

    @discardableResult
    public func run(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            + String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw LaunchdError("launchctl \(arguments.joined(separator: " ")) failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }
}

public struct SettingsStore: Sendable {
    public let url: URL

    public init() {
        self.init(url: URL(fileURLWithPath: "/Library/Application Support/PortalBitrate/settings.json"))
    }

    public init(url: URL) {
        self.url = url
    }

    public func load() -> RelaySettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? RelayCoding.decoder.decode(RelaySettings.self, from: data)
    }

    public func save(_ settings: RelaySettings) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try RelayCoding.encoder.encode(settings).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public final class LegacyService: @unchecked Sendable {
    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let description: String
        public init(_ text: String) { description = text }
    }

    private let launchd: any LaunchdControl
    private let folder: URL
    private let lockPath: String
    private let publicStatus: URL
    private let files: FileManager
    private let pause: (TimeInterval) -> Void

    public init(launchd: any LaunchdControl,
                folder: URL = URL(fileURLWithPath: PortalBitrate.legacyFolder),
                lockPath: String = "/var/run/portal-lab-capture.lock",
                publicStatus: URL = URL(fileURLWithPath: PortalBitrate.legacyPublicStatus),
                files: FileManager = .default,
                pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.launchd = launchd
        self.folder = folder
        self.lockPath = lockPath
        self.publicStatus = publicStatus
        self.files = files
        self.pause = pause
    }

    public var relayLoaded: Bool { launchd.isLoaded(PortalBitrate.legacyLabel) }

    public var helperLoaded: Bool { launchd.isLoaded(PortalBitrate.legacyHelperLabel) }

    public var installed: Bool { files.fileExists(atPath: folder.appendingPathComponent("auto-config.json").path) }

    public func importedSettings() -> RelaySettings? {
        let configuration = folder.appendingPathComponent("auto-config.json")
        guard let data = files.contents(atPath: configuration.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let network = object["network"] as? [String: Any],
              let profile = object["profile"] as? String, let bitrates = BitrateProfile(rawValue: profile),
              let ps5IP = network["ps5_ip"] as? String, let portalIP = network["portal_ip"] as? String,
              let ps5MAC = object["ps5_mac"] as? String, let portalMAC = object["portal_mac"] as? String else { return nil }
        let adapter = files.contents(atPath: folder.appendingPathComponent("adapter-mac").path)
            .flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var confirm = true
        if let options = files.contents(atPath: folder.appendingPathComponent("options.json").path),
           let object = try? JSONSerialization.jsonObject(with: options) as? [String: Any], let saved = object["confirm"] as? Bool {
            confirm = saved
        }
        let settings = RelaySettings(enabled: relayLoaded || !launchd.isDisabled(PortalBitrate.legacyLabel), profile: bitrates, confirm: confirm,
                                     ps5IP: ps5IP, ps5MAC: ps5MAC, portalIP: portalIP, portalMAC: portalMAC, adapterMAC: adapter ?? "")
        return settings.problem == nil ? settings.normalized : nil
    }

    public func retire() throws {
        if relayLoaded {
            try launchd.run(["bootout", "system/\(PortalBitrate.legacyLabel)"])
            var waited: TimeInterval = 0
            while relayLoaded, waited < 60 {
                pause(0.5)
                waited += 0.5
            }
            if relayLoaded {
                throw Failure("The old service did not stop within 60 seconds. It was left as it was.")
            }
        }
        try launchd.run(["disable", "system/\(PortalBitrate.legacyLabel)"])
        if helperLoaded {
            _ = try? launchd.run(["bootout", "system/\(PortalBitrate.legacyHelperLabel)"])
        }
        _ = try? files.removeItem(at: publicStatus)
    }

    public func takeLock() throws {
        if let text = try? String(contentsOfFile: lockPath, encoding: .utf8) {
            let owner = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pid = Int32(owner) {
                if pid == getpid() { return }
                if Self.isRunning(pid), !startedAfterLock(pid) {
                    throw Failure("Another relay is already running (process \(pid)). Stop it before turning this one on.")
                }
            } else if !owner.isEmpty {
                throw Failure("\(lockPath) is in use by something else.")
            }
            try? files.removeItem(atPath: lockPath)
        }
        guard files.createFile(atPath: lockPath, contents: Data("\(getpid())".utf8), attributes: [.posixPermissions: 0o600]) else {
            throw Failure("Could not create \(lockPath).")
        }
    }

    public func releaseLock() {
        guard let text = FileManager.default.contents(atPath: lockPath).flatMap({ String(data: $0, encoding: .utf8) }),
              text.trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())" else { return }
        _ = try? files.removeItem(atPath: lockPath)
    }

    static func isRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    // Whoever holds the lock wrote it after starting, so a process that started later was only given the number of one
    // that died. The margin allows for the clock being set in between; without both times the lock counts as held.
    private func startedAfterLock(_ pid: Int32) -> Bool {
        guard let written = (try? files.attributesOfItem(atPath: lockPath))?[.modificationDate] as? Date,
              let started = Self.startTime(of: pid) else { return false }
        return started.timeIntervalSince(written) > 60
    }

    private static func startTime(of pid: Int32) -> Date? {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&query, UInt32(query.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(started.tv_sec) + TimeInterval(started.tv_usec) / 1_000_000)
    }
}
