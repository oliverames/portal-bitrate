import AppKit
import Foundation
import Observation
import os
import PortalCore
import ServiceManagement

@MainActor @Observable
final class RelayClient {
    static let shared = RelayClient()

    private(set) var status: RelayStatus?
    private(set) var installed = false
    private(set) var helperStatus = HelperState.status
    var busy = false
    var error: String?
    private(set) var connectionProblem: String?
    private(set) var pending: String?
    private var connection: NSXPCConnection?
    private var observer: NSObjectProtocol?

    enum HelperState {
        static var status: SMAppService.Status { SMAppService.daemon(plistName: PortalBitrate.relayPlist).status }
    }

    private init() {
        // A Sparkle update keeps the file name of the copy it replaces, so match the folder, not the bundle name.
        installed = Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent().path == "/Applications"
        connect()
        observer = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: PortalBitrate.statusNotification), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self?.refresh()
            }
        }
    }

    private func connect() {
        let connection = NSXPCConnection(machServiceName: PortalBitrate.relayLabel, options: .privileged)
        connection.setCodeSigningRequirement(PortalBitrate.requirement(for: PortalBitrate.relayLabel))
        connection.remoteObjectInterface = NSXPCInterface(with: RelayProtocol.self)
        let identity = ObjectIdentifier(connection)
        connection.invalidationHandler = { @Sendable [weak self] in
            Task { @MainActor in
                guard let self, let current = self.connection, ObjectIdentifier(current) == identity else { return }
                self.connection = nil
            }
        }
        connection.resume()
        self.connection = connection
    }

    private var proxy: (any RelayProtocol)? {
        if connection == nil { connect() }
        guard let connection else { return nil }
        return connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] error in
            Task { @MainActor in self?.handleFailure(error) }
        } as? any RelayProtocol
    }

    private func handleFailure(_ error: Error) {
        guard !busy else { return }
        connectionProblem = "The relay is not answering: \(error.localizedDescription)"
    }

    func refresh() {
        helperStatus = HelperState.status
        guard let proxy else { return }
        proxy.status(clientBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") { @Sendable [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                self.status = try? RelayCoding.decoder.decode(RelayStatus.self, from: data)
                if self.status != nil { self.connectionProblem = nil }
                self.restartIfOutdated()
            }
        }
    }

    func update(_ settings: RelaySettings) async -> String? {
        if connection == nil { connect() }
        guard let connection, let data = try? RelayCoding.encoder.encode(settings) else { return "The relay is not available." }
        busy = true
        defer {
            busy = false
            refresh()
        }
        return await withCheckedContinuation { continuation in
            // Exactly one of the reply and the error handler resumes the continuation.
            let finish = OneShot(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                finish(.failure("The relay is not answering: \(error.localizedDescription)"))
            } as? any RelayProtocol
            guard let proxy else {
                finish(.failure("The relay is not available."))
                return
            }
            proxy.update(data) { @Sendable reply in
                let answer = try? RelayCoding.decoder.decode(RelayReply.self, from: reply)
                finish(.answer(answer))
            }
        }
        .resolved(into: self)
    }

    func apply(_ status: RelayStatus) { self.status = status }

    func detect(seconds: Int) async -> Detection? {
        if connection == nil { connect() }
        guard let connection else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Detection?, Never>) in
            let once = DetectOnce(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in once(nil) } as? any RelayProtocol
            guard let proxy else {
                once(nil)
                return
            }
            proxy.detect(seconds: seconds) { @Sendable data in once(try? JSONDecoder().decode(Detection.self, from: data)) }
        }
    }

    var choice: String { pending ?? status?.choice ?? "off" }

    var confirmOn: Bool { status?.confirm ?? true }

    var confirmationText: (text: String, warning: Bool)? {
        guard let target = status?.session.confirmedTargetMbps else { return nil }
        let value = target.formatted(.number.precision(.fractionLength(0)))
        return (status?.profile ?? .recommended).accepts(targetMbps: target)
            ? ("PS5 confirmed a \(value) Mbps target", false)
            : ("PS5 ignored the boost: target \(value) Mbps", true)
    }

    var lastBoost: String? {
        guard let date = status?.lastEdit else { return nil }
        return "Last boost: " + date.formatted(date: .abbreviated, time: .shortened)
    }

    var missedBoostText: String? {
        status?.missedBoost.map { "Boost not applied at \($0.formatted(date: .omitted, time: .shortened)). Reconnect to retry." }
    }

    func choose(_ choice: String) async {
        guard !busy, choice != pending, pending != nil || status?.isInEffect(choice) != true else { return }
        pending = choice
        // Just after launch the devices to send back are unknown until the relay answers.
        for _ in 0..<20 where status == nil {
            refresh()
            try? await Task.sleep(for: .seconds(1))
            guard pending == choice else { return }
        }
        guard let status else {
            error = "The relay is not answering."
            pending = nil
            return
        }
        guard !status.isInEffect(choice) else {
            pending = nil
            return
        }
        var settings = currentSettings
        settings.enabled = choice != "off"
        if let profile = BitrateProfile(rawValue: choice) { settings.profile = profile }
        let problem = await update(settings)
        for _ in 0..<20 where problem == nil {
            if self.status?.isInEffect(choice) == true { break }
            try? await Task.sleep(for: .seconds(1))
            // A later choice has taken over.
            guard pending == choice else { return }
            refresh()
        }
        if self.status?.isInEffect(choice) != true { error = "The relay has not confirmed the change yet." }
        pending = nil
        refresh()
    }

    var keepAwakeOn: Bool { status?.keepAwake ?? false }

    func setKeepAwake(_ on: Bool) async {
        guard !busy else { return }
        var settings = currentSettings
        settings.keepAwake = on
        _ = await update(settings)
    }

    func setConfirm(_ on: Bool) async {
        guard !busy else { return }
        var settings = currentSettings
        settings.confirm = on
        _ = await update(settings)
    }

    var currentSettings: RelaySettings {
        RelaySettings(enabled: status?.enabled ?? true, profile: status?.profile ?? .recommended, confirm: status?.confirm ?? true,
                      ps5IP: Settings.known(status?.network?.ps5IP), ps5MAC: status?.ps5MAC ?? "",
                      portalIP: Settings.known(status?.network?.portalIP), portalMAC: status?.portalMAC ?? "",
                      adapterMAC: status?.adapterMAC ?? "", keepAwake: status?.keepAwake)
    }

    private static let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    private var restartRequestedFor: String?

    private func restartIfOutdated() {
        guard let status, status.shouldRestart(forApp: Self.appBuild, installed: installed,
                                               alreadyAsked: restartRequestedFor) else { return }
        restartRequestedFor = status.buildVersion
        log.notice("Relay build \(status.buildVersion, privacy: .public) is older than app build \(Self.appBuild, privacy: .public); restarting it")
        restart()
    }

    func restart() {
        guard let proxy else { return }
        proxy.restart { @Sendable _ in }
    }

    // MARK: - Registration (the same flow as Ping Warden's helper setup)

    private(set) var registering = false
    private var registrationTask: Task<Void, Never>?
    private let log = Logger(subsystem: "com.oliverames.PortalBitrate", category: "registration")

    func registerHelper() {
        guard registrationTask == nil else {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        let service = SMAppService.daemon(plistName: PortalBitrate.relayPlist)
        log.notice("Registration requested, status \(service.status.rawValue)")
        error = nil
        switch service.status {
        case .enabled:
            refresh()
            return
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
        default:
            if let problem = submit(service) {
                fail(problem)
                return
            }
        }
        registering = true
        registrationTask = Task { [weak self] in
            await self?.waitForApproval(service)
        }
    }

    private func submit(_ service: SMAppService) -> String? {
        do {
            try service.register()
            log.notice("Registration submitted, status \(service.status.rawValue)")
            return nil
        } catch let failure as NSError {
            log.error("Registration refused: \(failure.domain, privacy: .public) \(failure.code) \(failure.localizedDescription, privacy: .public)")
            if service.status == .enabled || service.status == .requiresApproval || Self.isPendingApproval(failure) {
                return nil
            }
            return failure.localizedDescription
        }
    }

    private func waitForApproval(_ service: SMAppService) async {
        let started = Date()
        var openedLoginItems = false
        var lastRetry = started
        var retries = 3
        defer {
            registering = false
            registrationTask = nil
            helperStatus = service.status
        }
        while Date().timeIntervalSince(started) < 120, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            helperStatus = service.status
            switch helperStatus {
            case .enabled:
                log.notice("Relay approved")
                refresh()
                return
            case .requiresApproval:
                if !openedLoginItems, Date().timeIntervalSince(started) >= 3 {
                    openedLoginItems = true
                    SMAppService.openSystemSettingsLoginItems()
                }
            default:
                if retries > 0, Date().timeIntervalSince(lastRetry) >= 5 {
                    retries -= 1
                    lastRetry = Date()
                    if let problem = submit(service) {
                        fail(problem)
                        return
                    }
                }
            }
        }
        if helperStatus != .enabled {
            fail(helperStatus == .requiresApproval
                 ? "The relay is still waiting for approval. Turn on Portal Boost in System Settings > General > Login Items & Extensions."
                 : "macOS did not accept the relay's registration.")
        }
    }

    nonisolated static func isPendingApproval(_ error: NSError) -> Bool {
        (error.domain == "SMAppServiceErrorDomain" || error.domain == NSPOSIXErrorDomain) && error.code == Int(EPERM)
    }

    private func fail(_ message: String) {
        log.error("Registration failed: \(message, privacy: .public)")
        error = "Relay setup: \(message)"
        Notifier.post(.relaySetup, title: "Portal Boost's relay isn't set up", body: message)
    }

    var openSettings: (@MainActor () -> Void)?

    func uninstall() {
        let alert = NSAlert()
        alert.messageText = "Uninstall Portal Boost?"
        alert.informativeText = "The relay stops and hands your PS5 and Portal their real addresses back, then Portal Boost " +
            "moves to the Trash."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            try? await SMAppService.daemon(plistName: PortalBitrate.relayPlist).unregister()
            try? await SMAppService.mainApp.unregister()
            NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, _ in
                Task { @MainActor in NSApp.terminate(nil) }
            }
        }
    }

    func approveHelper() {
        registerHelper()
    }

    var loginItemEnabled: Bool { SMAppService.mainApp.status == .enabled }

    func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            self.error = "Open at Login could not be changed: \(error.localizedDescription)"
        }
    }
}

enum UpdateOutcome: Sendable {
    case answer(RelayReply?)
    case failure(String)

    @MainActor func resolved(into client: RelayClient) -> String? {
        switch self {
        case .answer(let reply):
            if let status = reply?.status { client.apply(status) }
            return reply?.error
        case .failure(let text):
            return text
        }
    }
}

final class DetectOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Detection?, Never>?
    private let lock = NSLock()
    init(_ continuation: CheckedContinuation<Detection?, Never>) { self.continuation = continuation }
    func callAsFunction(_ value: Detection?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

final class OneShot: @unchecked Sendable {
    private var continuation: CheckedContinuation<UpdateOutcome, Never>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<UpdateOutcome, Never>) { self.continuation = continuation }

    func callAsFunction(_ value: UpdateOutcome) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
