import Darwin
import Foundation
import IOKit.pwr_mgt
import Synchronization
import PortalCore
import PortalEngine

final class RelayService: NSObject, NSXPCListenerDelegate, RelayProtocol, @unchecked Sendable {
    private var controller: RelayController!
    private let queue = DispatchQueue(label: "com.oliverames.PortalBitrate.relay")
    private let logQueue = DispatchQueue(label: "com.oliverames.PortalBitrate.relay.log")
    private let logURL = URL(fileURLWithPath: "/Library/Logs/PortalBitrate/relay.log")
    private var status: RelayStatus!

    override init() {
        super.init()
        let store = SettingsStore()
        let environment = SystemConfigurationEnvironment()
        let transport = PcapTransport(queue: queue)
        let timeline = DispatchTimeline(queue: queue)
        let legacy = LegacyService(launchd: ProcessLaunchd())
        let log: @Sendable (String) -> Void = { [weak self] line in self?.write(line) }
        let changed: @Sendable () -> Void = { [weak self] in self?.publish() }
        let controller = RelayController(dependencies: .init(
            store: store, environment: environment, transport: transport, timeline: timeline, legacy: legacy,
            offThread: { work in DispatchQueue.global(qos: .utility).async(execute: work) },
            log: log, changed: changed), saved: store.load())
        self.controller = controller
        // launchd creates the log folder for stdout before the relay runs, root-only on a fresh Mac, so
        // without this no one else could read relay.log or the world-readable status.json in it.
        for (path, mode) in [(logURL.deletingLastPathComponent().path, 0o755), (logURL.path, 0o644)] {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        self.status = controller.status(buildVersion: build)
        controller.start()
        observeExit()
        observeSleep()
        watchForHangs()
        refreshStatusFilePeriodically()
        watchForUpdates()
    }

    // MARK: - Hang watchdog

    // launchd restarts only exited processes, so a relay stuck on its own queue would linger in the path.
    // This watchdog runs on a separate queue and exits after 30s without a heartbeat from the relay
    // queue, so launchd replaces it with a fresh relay.
    private let heartbeat = Mutex<TimeInterval>(ProcessInfo.processInfo.systemUptime)
    private let watchdogQueue = DispatchQueue(label: "com.oliverames.PortalBitrate.relay.watchdog")
    private var watchdog: DispatchSourceTimer?

    private func watchForHangs() {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let silent = now - self.heartbeat.withLock { $0 }
            if silent > 30 {
                let line = "ERROR: The relay stopped responding for \(Int(silent)) seconds. Exiting so launchd starts a fresh relay.\n"
                FileHandle.standardError.write(Data(line.utf8))
                exit(70)
            }
            self.queue.async { [weak self] in
                self?.heartbeat.withLock { $0 = ProcessInfo.processInfo.systemUptime }
            }
        }
        timer.resume()
        watchdog = timer
    }

    // MARK: - RelayProtocol

    func status(clientBuild: String, withReply reply: @escaping (Data) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            reply((try? RelayCoding.encoder.encode(self.status)) ?? Data())
        }
    }

    func update(_ settings: Data, withReply reply: @escaping (Data) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let answer: RelayReply
            if let requested = try? RelayCoding.decoder.decode(RelaySettings.self, from: settings) {
                let problem = self.controller.apply(requested)
                answer = RelayReply(status: self.controller.status(buildVersion: self.status.buildVersion), error: problem)
            } else {
                answer = RelayReply(error: "The settings could not be read.")
            }
            self.publish()
            reply((try? RelayCoding.encoder.encode(answer)) ?? Data())
        }
    }

    func restart(withReply reply: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            reply(true)
            self.controller.stopForExit { exit(0) }
        }
    }

    func detect(seconds: Int, withReply reply: @escaping (Data) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.controller.detect(seconds: TimeInterval(min(max(seconds, 5), 120))) { detection in
                reply((try? JSONEncoder().encode(detection)) ?? Data())
            }
        }
    }

    // MARK: - Status

    private func publish() {
        status = controller.status(buildVersion: status.buildVersion)
        holdMacAwake(controller.settings.holdsMacAwake)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(rawValue: PortalBitrate.statusNotification), object: nil, deliverImmediately: true)
        scheduleStatusFile()
    }

    // MARK: - Updates

    private var updateTimer: DispatchSourceTimer?

    private var appInfoURL: URL {
        // launchd starts the relay with a relative argv[0].
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        let executable = length > 0 ? String(cString: buffer) : (Bundle.main.executablePath ?? "")
        return URL(fileURLWithPath: executable).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
    }

    private func installedBuild() -> String? {
        (NSDictionary(contentsOf: appInfoURL) as? [String: Any])?["CFBundleVersion"] as? String
    }

    private func watchForUpdates() {
        guard let launched = installedBuild() else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self, let current = self.installedBuild(), current != launched,
                  !self.controller.status(buildVersion: self.status.buildVersion).inPath else { return }
            self.updateTimer?.cancel()
            self.write("The app was updated to build \(current). Restarting the relay on the new build.")
            self.controller.stopForExit { exit(0) }
        }
        timer.resume()
        updateTimer = timer
    }

    // MARK: - Status file

    private let statusURL = URL(fileURLWithPath: "/Library/Logs/PortalBitrate/status.json")
    private var statusFilePending = false
    private var statusTimer: DispatchSourceTimer?

    private func scheduleStatusFile() {
        guard !statusFilePending else { return }
        statusFilePending = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.statusFilePending = false
            self.writeStatusFile()
        }
    }

    private func writeStatusFile() {
        guard let data = try? RelayCoding.encoder.encode(controller.status(buildVersion: status.buildVersion)) else { return }
        let url = statusURL
        logQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o755])
            guard (try? data.write(to: url, options: .atomic)) != nil else { return }
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
    }

    private func refreshStatusFilePeriodically() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 30)
        timer.setEventHandler { [weak self] in self?.writeStatusFile() }
        timer.resume()
        statusTimer = timer
    }

    private func write(_ line: String) {
        logQueue.async {
            let now = Date()
            let stamp = Self.stamp.string(from: now) + "  "
            guard let data = (stamp + line + "\n").data(using: .utf8) else { return }
            // launchd sends stdout and stderr to this same file, so writing both would double every line.
            LogRotation.rotateIfNeeded(self.logURL)
            try? FileManager.default.createDirectory(at: self.logURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o755])
            if let handle = try? FileHandle(forWritingTo: self.logURL) {
                defer { try? handle.close() }
                try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: self.logURL, options: .atomic)
            }
        }
    }

    // MARK: - Leaving

    private func observeExit() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { [weak self] in
            self?.controller.stopForExit { exit(0) }
        }
        source.resume()
        termination = source
    }

    private var termination: DispatchSourceSignal?

    // MARK: - Sleep

    private var awakeAssertion: IOPMAssertionID?

    private func holdMacAwake(_ hold: Bool) {
        if hold, awakeAssertion == nil {
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "Portal Boost keeps this Mac awake for the PlayStation Portal" as CFString, &id)
            if result == kIOReturnSuccess {
                awakeAssertion = id
                write("Keeping this Mac awake while the boost is on.")
            } else {
                write("Could not keep this Mac awake (IOKit error \(result)).")
            }
        } else if !hold, let id = awakeAssertion {
            IOPMAssertionRelease(id)
            awakeAssertion = nil
            write("No longer keeping this Mac awake.")
        }
    }

    // From IOMessage.h (`iokit_common_msg`), which Swift can't import.
    private static let canSystemSleep: natural_t = 0xE000_0270
    private static let systemWillSleep: natural_t = 0xE000_0280
    private static let systemHasPoweredOn: natural_t = 0xE000_0300
    private var powerConnection: io_connect_t = 0
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0

    private func observeSleep() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        powerConnection = IORegisterForSystemPower(refcon, &powerPort, { refcon, _, message, argument in
            guard let refcon else { return }
            Unmanaged<RelayService>.fromOpaque(refcon).takeUnretainedValue().power(message, Int(bitPattern: argument))
        }, &powerNotifier)
        guard powerConnection != 0, let powerPort else {
            write("Could not watch for sleep; the relay won't step out before this Mac sleeps.")
            return
        }
        IONotificationPortSetDispatchQueue(powerPort, queue)
    }

    private func power(_ message: natural_t, _ notification: Int) {
        let connection = powerConnection
        switch message {
        case Self.canSystemSleep:
            IOAllowPowerChange(connection, notification)
        case Self.systemWillSleep:
            controller.prepareForSleep { IOAllowPowerChange(connection, notification) }
        case Self.systemHasPoweredOn:
            controller.wake()
        default:
            break
        }
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private func isAdministrator(_ uid: uid_t) -> Bool {
        if uid == 0 { return true }
        guard let entry = getpwuid(uid) else { return false }
        var count: Int32 = 256
        var groups = [Int32](repeating: 0, count: Int(count))
        guard getgrouplist(entry.pointee.pw_name, Int32(bitPattern: entry.pointee.pw_gid), &groups, &count) == 0 else { return false }
        return groups.prefix(Int(count)).contains(80)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard isAdministrator(connection.effectiveUserIdentifier) else { return false }
        connection.setCodeSigningRequirement(PortalBitrate.requirement(for: PortalBitrate.appIdentifier))
        connection.exportedInterface = NSXPCInterface(with: RelayProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
}

let service = RelayService()
let listener = NSXPCListener(machServiceName: PortalBitrate.relayLabel)
listener.delegate = service
listener.resume()
dispatchMain()