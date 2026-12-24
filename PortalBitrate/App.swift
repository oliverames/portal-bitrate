import AppKit
import PortalCore
import ServiceManagement
import Sparkle
import SwiftUI
import UserNotifications

@main
struct PortalBitrateApp: App {
    @NSApplicationDelegateAdaptor(MenuController.self) private var controller

    var body: some Scene {
        // An app needs a scene, but SwiftUI's own Settings window would open empty.
        SwiftUI.Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { controller.openSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

@MainActor
final class MenuController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let relay = RelayClient.shared
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var menuOpen = false
    private var shown = ""
    private var settingsWindow: NSWindow?
    private var drawnIcon = ""

    private let choices: [(value: String, title: String)] = [
        ("off", "Off"), ("35", "35 Mbps"), ("45", "45 Mbps"), ("55", "55 Mbps"), ("65", "65 Mbps (recommended)"),
        ("100", "100 Mbps"), ("200", "200 Mbps (experimental)"),
    ]

    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text), ["portalboost", "portalbitrate"].contains(url.scheme),
              let value = url.pathComponents.dropFirst().first else { return }
        switch url.host() {
        case "bitrate" where value == "off" || BitrateProfile(rawValue: value) != nil:
            Task { @MainActor in await relay.choose(value) }
        default:
            break
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        relay.openSettings = { [weak self] in self?.openSettings() }
        UNUserNotificationCenter.current().delegate = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "PortalBoost"
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        updateIcon()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.drawnIcon = ""
                self?.updateIcon()
            }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // .common keeps the timer firing while the menu is being tracked.
        RunLoop.main.add(timer, forMode: .common)
        offerSetupIfNeeded()
    }

    private func offerSetupIfNeeded() {
        guard relay.installed, relay.helperStatus != .enabled else { return }
        let key = "explainedRelay"
        guard !UserDefaults.standard.bool(forKey: key) else {
            relay.registerHelper()
            return
        }
        UserDefaults.standard.set(true, forKey: key)
        let alert = NSAlert()
        alert.messageText = "Allow Portal Boost's Relay"
        alert.informativeText = "Portal Boost raises your Portal's bitrate with a small relay that runs in the background. " +
            "macOS asks you to allow it once in Login Items, and after that changing the bitrate never needs a password."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { relay.registerHelper() }
    }

    private func tick() {
        updateIcon()
        openSetupOnce()
        notifyMissedBoost()
        if menuOpen, signature != shown { rebuild() }
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let running = relay.status?.state == .running
        let text = summary
        let state = "\(running)|\(text)"
        if state != drawnIcon {
            drawnIcon = state
            button.image = NSImage(systemSymbolName: running ? "gamecontroller.fill" : "gamecontroller",
                                   accessibilityDescription: text)
            button.toolTip = "Portal Boost: \(text)"
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let target: CGFloat = switch (relay.busy, reduceMotion) {
        case (false, _): 1
        case (true, true): 0.5
        case (true, false): button.alphaValue > 0.6 ? 0.3 : 1
        }
        guard button.alphaValue != target else { return }
        guard !reduceMotion else {
            button.alphaValue = target
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = relay.busy ? 0.45 : 0.15
            button.animator().alphaValue = target
        }
    }

    private var summary: String {
        guard relay.installed else { return "Service not installed" }
        if let pending = relay.pending {
            return pending == "off" ? "Turning the boost off…" : "Switching to \(pending) Mbps…"
        }
        guard let status = relay.status else { return "Waiting for the relay" }
        if status.needsSetup == true { return status.setupProgress ?? "Finding your PS5 and Portal…" }
        switch status.state {
        case .running: return "Boost on: \(status.profile.megabits) Mbps" + (status.onWiFi == true ? " over Wi-Fi" : "")
        case .disabled: return "Boost off"
        case .waiting: return "Waiting for the relay"
        case .error: return "Relay needs attention"
        case .stopped: return "Relay stopped"
        }
    }

    private var signature: String {
        [summary, relay.status?.lastEdit?.timeIntervalSince1970.description ?? "",
         relay.missedBoostText ?? "", relay.error ?? "", relay.status?.error ?? "", relay.connectionProblem ?? "", relay.confirmationText?.text ?? "",
         "\(relay.confirmOn)", relay.choice, "\(relay.busy)", "\(relay.installed)", "\(relay.helperStatus.rawValue)", "\(relay.registering)"].joined(separator: "|")
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        relay.refresh()
        rebuild()
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func rebuild() {
        shown = signature
        menu.removeAllItems()
        if relay.busy {
            menu.addItem(spinnerItem(summary))
        } else {
            let head = action(summary, #selector(openSettings))
            head.image = symbol(statusSymbol.name, statusSymbol.description)
            head.subtitle = statusDetail
            menu.addItem(head)
        }
        for warning in warnings {
            let item = action(warning, #selector(openSettings))
            item.image = symbol("exclamationmark.triangle", "Warning")
            menu.addItem(item)
        }
        if relay.status?.needsSetup == true {
            menu.addItem(.separator())
            menu.addItem(action("Set Up Devices…", #selector(openSettings)))
        }
        if relay.installed {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Bitrate"))
            for choice in choices {
                let item = NSMenuItem(title: choice.title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = choice.value
                item.state = relay.choice == choice.value ? .on : .off
                item.isEnabled = !relay.busy
                menu.addItem(item)
            }
        }
        if relay.helperStatus != .enabled {
            menu.addItem(.separator())
            if relay.registering {
                menu.addItem(spinnerItem("Waiting for approval in System Settings…"))
            }
            let approve = action(relay.registering ? "Open Login Items…" : "Approve Relay in System Settings…", #selector(approveHelper))
            approve.image = symbol("lock.open", "Approval needed")
            approve.subtitle = "Lets Portal Boost change the bitrate without a password"
            menu.addItem(approve)
        }
        menu.addItem(.separator())
        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        menu.addItem(action("Check for Updates…", #selector(checkForUpdates)))
        menu.addItem(.separator())
        menu.addItem(action("Quit Portal Boost", #selector(quit), key: "q"))
    }

    private var statusSymbol: (name: String, description: String) {
        guard relay.installed else { return ("exclamationmark.triangle", "Not installed") }
        guard let status = relay.status else { return ("clock", "Waiting") }
        if status.needsSetup == true { return ("magnifyingglass", "Setting up") }
        switch status.state {
        case .running: return ("checkmark.circle", "Boost on")
        case .disabled: return ("pause.circle", "Boost off")
        case .waiting: return ("clock", "Waiting")
        case .error, .stopped: return ("exclamationmark.triangle", "Needs attention")
        }
    }

    private var statusDetail: String? {
        var parts: [String] = []
        if let confirmation = relay.confirmationText, !confirmation.warning { parts.append(confirmation.text) }
        if let last = relay.lastBoost { parts.append(last) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var warnings: [String] {
        var rows: [String] = []
        if let confirmation = relay.confirmationText, confirmation.warning { rows.append(confirmation.text) }
        if let missed = relay.missedBoostText { rows.append(missed) }
        if relay.status?.state == .error, let reason = relay.status?.error { rows.append(reason) }
        if let error = relay.error { rows.append(error) }
        if let problem = relay.connectionProblem, relay.helperStatus == .enabled { rows.append(problem) }
        return rows
    }

    private func symbol(_ name: String, _ description: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    private func spinnerItem(_ text: String) -> NSMenuItem {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .menuFont(ofSize: 0)
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [spinner, label])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 14, bottom: 3, right: 14)
        stack.frame = NSRect(x: 0, y: 0, width: max(240, stack.fittingSize.width), height: 22)
        let item = NSMenuItem()
        item.view = stack
        item.setAccessibilityLabel(text)
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        Task { @MainActor in await relay.choose(value) }
    }

    @objc private func approveHelper() { relay.approveHelper() }

    @objc func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(relay: relay)))
            window.title = "Portal Boost Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func checkForUpdates() {
        NSApp.activate()
        updater.checkForUpdates(nil)
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        await MainActor.run { openSettings() }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    private var openedSetup = false
    private func openSetupOnce() {
        guard !openedSetup, relay.status?.needsSetup == true else { return }
        openedSetup = true
        openSettings()
    }

    private func notifyMissedBoost() {
        guard let missed = relay.status?.missedBoost, let text = relay.missedBoostText else { return }
        let key = "notifiedMissedBoost"
        let stamp = missed.timeIntervalSince1970
        guard UserDefaults.standard.double(forKey: key) < stamp else { return }
        UserDefaults.standard.set(stamp, forKey: key)
        Notifier.post(.missedBoost, title: "Portal boost not applied", body: text)
    }
}

enum Notifier {
    enum Kind: String {
        case missedBoost, relaySetup
    }

    static func post(_ kind: Kind, title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = "portal-boost"
        let request = UNNotificationRequest(identifier: "portal-boost-\(kind.rawValue)", content: content, trigger: nil)
        center.requestAuthorization(options: [.alert, .sound]) { @Sendable granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }
}