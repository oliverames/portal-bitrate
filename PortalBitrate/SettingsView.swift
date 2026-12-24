import SwiftUI
import PortalCore
import PortalEngine

struct SettingsView: View {
    let relay: RelayClient
    @State private var settings = Settings()
    @State private var adapters: [WiredAdapter] = []
    @State private var saving = false
    @State private var problem: String?
    @State private var detecting = false
    @State private var detectText = "Find your PS5 and Portal automatically."
    @State private var openAtLogin = false

    var body: some View {
        Form {
            if relay.status?.needsSetup == true {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(relay.status?.setupProgress ?? RelaySettings.setupMessage).font(.callout.weight(.medium))
                        Text("""
                            Portal Boost sets itself up: it finds your PS5 on the network and your Portal the first time \
                            it connects, by their hardware addresses, so there's nothing to reserve in your router. If you \
                            have more than one PS5, use Detect to choose.
                            """)
                        .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                HStack {
                    if detecting { ProgressView().controlSize(.small) }
                    Text(detectText).font(.callout).foregroundStyle(detecting ? .primary : .secondary)
                    Spacer()
                    Button(detecting ? "Detecting…" : "Detect") { detect() }
                        .disabled(detecting || relay.helperStatus != .enabled)
                }
            }
            Section("PlayStation 5") {
                addressField("Hardware address", text: $settings.ps5MAC, prompt: "a4:5e:60:12:34:56")
                addressField("IP address", text: $settings.ps5IP, prompt: "Automatic")
            }
            Section("PlayStation Portal") {
                addressField("Hardware address", text: $settings.portalMAC, prompt: "a4:5e:60:65:43:21")
                addressField("IP address", text: $settings.portalIP, prompt: "Automatic")
            }
            Section {
                Picker("Preferred wired connection", selection: $settings.adapterMAC) {
                    Text("Automatic").tag("")
                    if !settings.adapterMAC.isEmpty, !adapters.contains(where: { $0.mac.description == settings.adapterMAC }) {
                        Text("\(settings.adapterMAC) (not connected)").tag(settings.adapterMAC)
                    }
                    ForEach(adapters) { adapter in
                        Text(adapter.label).tag(adapter.mac.description)
                    }
                }
            } header: {
                Text("This Mac")
            } footer: {
                Text("Portal Boost uses any wired connection that reaches your PS5, and Wi-Fi only when none does. Ethernet works best.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                if let message = problem ?? (relay.status?.state == .error ? relay.status?.error : nil) ?? relay.error,
                   message != RelaySettings.setupMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                HStack {
                    Text("IP addresses fill in by themselves; the hardware addresses are what count.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(saving ? "Saving…" : "Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(saving || relay.busy || settings == Settings(from: relay.status))
                }
            }
            generalSection
        }
        .formStyle(.grouped)
        .frame(width: 480)
        // A grouped form has no height of its own; without this the window opens as a bare title bar.
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            relay.refresh()
            settings = Settings(from: relay.status)
            adapters = Adapters.current()
            openAtLogin = relay.loginItemEnabled
        }
    }

    private func addressField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .font(.body.monospaced())
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder private var generalSection: some View {
        Section {
            Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: { _ in
                relay.toggleLoginItem()
                openAtLogin = relay.loginItemEnabled
            }))
            Toggle(isOn: Binding(get: { relay.confirmOn }, set: { on in
                Task { @MainActor in await relay.setConfirm(on) }
            })) {
                Text("Confirm the PS5's target")
                Text("Waits a few seconds for the PS5 to state the bitrate it accepted, and shows it in the menu.")
            }
            .disabled(relay.busy || relay.helperStatus != .enabled)
            Toggle(isOn: Binding(get: { relay.keepAwakeOn }, set: { on in
                Task { @MainActor in await relay.setKeepAwake(on) }
            })) {
                Text("Keep this Mac awake")
                Text("Stops idle sleep while the boost is on, so the Portal is boosted whenever it connects. The display still sleeps, and closing a laptop's lid still puts it to sleep.")
            }
            .disabled(relay.busy || relay.helperStatus != .enabled)
            LabeledContent("Relay") {
                if relay.helperStatus == .enabled {
                    Label("Approved", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else {
                    Button(relay.registering ? "Open Login Items…" : "Approve in System Settings…") { relay.approveHelper() }
                }
            }
            HStack {
                Spacer()
                Button("Uninstall Portal Boost…", role: .destructive) { relay.uninstall() }
            }
        } header: {
            Text("General")
        } footer: {
            Text("These apply right away.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func detect() {
        detecting = true
        detectText = "Looking for your PS5. Start a connection on your Portal now."
        Task { @MainActor in
            let found = await relay.detect(seconds: 60)
            detecting = false
            guard let found else {
                detectText = "The relay couldn't be asked. Make sure it's approved in Login Items."
                return
            }
            let console = found.consoles.first { $0.type == "PS5" } ?? found.consoles.first
            let portal = found.searchers.first { $0.mac.isSonyInteractive } ?? found.searchers.first
            if let console {
                settings.ps5MAC = console.mac.description
                settings.ps5IP = console.ip.description
            }
            if let portal {
                settings.portalMAC = portal.mac.description
                settings.portalIP = portal.ip.description
            }
            switch (console, portal) {
            case let (console?, _?):
                detectText = "Found \(console.name ?? "your PS5") and your Portal. Click Save."
            case let (console?, nil):
                detectText = "Found \(console.name ?? "your PS5"), but no Portal connected. Click Detect and start a connection on the Portal."
            case (nil, _?):
                detectText = "Found your Portal, but no PS5 answered. Turn on the PS5 or put it in rest mode, and try again."
            case (nil, nil):
                detectText = "Nothing answered. Turn on the PS5, click Detect, then start a connection on the Portal."
            }
            let others = found.consoles.filter { $0.type == "PS5" && $0.mac != console?.mac }
            if let console, let other = others.first {
                detectText += " This is the PS5 at \(console.mac). \(others.count == 1 ? "Another PS5" : "\(others.count) more PS5 consoles") answered: "
                    + "\(other.name ?? "PS5") (\(other.mac))\(others.count == 1 ? "" : " and others"). Enter its hardware address instead if that one is yours."
            }
        }
    }

    private func save() {
        saving = true
        var requested = settings.settings
        // First setup leaves the boost off until a bitrate is picked, as automatic setup does.
        if relay.status?.needsSetup == true { requested.enabled = false }
        requested.confirm = relay.confirmOn
        requested.keepAwake = relay.status?.keepAwake
        Task { @MainActor in
            problem = await relay.update(requested)
            saving = false
            if problem == nil { settings = Settings(from: relay.status) }
        }
    }
}

struct Settings: Equatable {
    var ps5IP = ""
    var ps5MAC = ""
    var portalIP = ""
    var portalMAC = ""
    var adapterMAC = ""
    var enabled = true
    var profile: BitrateProfile = .recommended
    var confirm = true

    init(from status: RelayStatus?) {
        ps5IP = Self.known(status?.network?.ps5IP)
        portalIP = Self.known(status?.network?.portalIP)
        ps5MAC = status?.ps5MAC ?? ""
        portalMAC = status?.portalMAC ?? ""
        adapterMAC = status?.adapterMAC ?? ""
        enabled = status?.enabled ?? true
        profile = status?.profile ?? .recommended
        confirm = status?.confirm ?? true
    }

    init() {}

    static func known(_ text: String?) -> String {
        guard let text, let ip = IPv4Address(text), !ip.isUnspecified else { return "" }
        return text
    }

    var settings: RelaySettings {
        RelaySettings(enabled: enabled, profile: profile, confirm: confirm, ps5IP: ps5IP.trimmed, ps5MAC: ps5MAC.hardwareAddress,
                      portalIP: portalIP.trimmed, portalMAC: portalMAC.hardwareAddress, adapterMAC: adapterMAC)
    }
}

enum Adapters {
    static func current() -> [PortalEngine.WiredAdapter] {
        SystemConfigurationEnvironment().wiredAdapters()
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var hardwareAddress: String { trimmed.replacingOccurrences(of: "-", with: ":").lowercased() }
}

#Preview("Settings") {
    SettingsView(relay: .shared)
}
