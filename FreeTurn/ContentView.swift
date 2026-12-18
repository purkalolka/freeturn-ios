import SwiftUI

struct ContentView: View {
    @StateObject private var vpn = VPNController()
    @State private var logText: String = ""
    @State private var logTimer: Timer?
    @State private var captchaURL: String?
    @State private var showLog = false
    @State private var exportFile: LogExport?
    @State private var showVKSignIn = false
    @State private var importSheet: ImportSource?
    @State private var importText: String?
    @State private var pendingImport: ConfigurationImport?
    @State private var importError = ""
    @State private var showImportError = false
    @State private var confirmImport = false
    @State private var wireGuard = ImportedWireGuardStore.read()
    private enum ImportSource: String, Identifiable {
        case camera, paste
        var id: String { rawValue }
    }
    @State private var preparingVKSignIn = false
    @State private var confirmPauseForSignIn = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    private let control = ControlClient.shared

    @AppStorage("clientId") private var clientId: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    @AppStorage("freeturnLink") private var freeturnLink: String = ""
    @AppStorage("vkLink") private var vkLink: String = ""
    // A convenience flag only. The session itself lives in the extension's private data.
    @AppStorage("vkSessionUsedByTunnel") private var vkSessionUsedByTunnel = false

    private var connectionInput: ConnectionInput? {
        guard wireGuard == nil else { return nil }
        return ConnectionInput(shareLink: freeturnLink, callLink: vkLink)
    }

    private var canStart: Bool { wireGuard != nil || connectionInput != nil }
    private var canImport: Bool { !vpn.active && !vpn.starting && !preparingVKSignIn }

    private var durableLogURL: URL? {
        let sharedDate = SharedLog.fileModifiedAt ?? .distantPast
        let receivedDate = AppLogArchive.fileModifiedAt ?? .distantPast
        if SharedLog.fileSize > 0 && sharedDate >= receivedDate.addingTimeInterval(-5) {
            return SharedLog.fileURL
        }
        if AppLogArchive.fileSize > 0 { return AppLogArchive.fileURL }
        return SharedLog.fileSize > 0 ? SharedLog.fileURL : nil
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    statusHeader

                    if let captcha = captchaURL, let url = URL(string: captcha) {
                        Button {
                            openURL(url)
                        } label: {
                            Label("Solve VK captcha in browser", systemImage: "safari.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }

                    if wireGuard != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("WireGuard / AmneziaWG", systemImage: "lock.shield")
                                .font(.headline)
                            Text("Direct profile. No FreeTurn link or VK sign-in needed. Only IPv4 traffic is routed through the VPN.")
                                .font(.footnote).foregroundColor(.secondary)
                            Button("Use a FreeTurn link instead") {
                                if ImportedWireGuardStore.remove() { wireGuard = nil }
                                else { showError("Could not remove the WireGuard profile.") }
                            }.disabled(!canImport)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        field(title: "freeturn link", placeholder: "freeturn://...", text: $freeturnLink)
                        if ConnectionInput.usesDirectShare(freeturnLink) {
                            Text("Direct connection: no call link or VK sign-in needed.")
                                .font(.footnote).foregroundColor(.secondary)
                        } else {
                            field(title: "VK Calls or VK WorkSpace invite", placeholder: "Paste a call link", text: $vkLink)
                        }
                    }

                    Button { importSheet = .camera } label: {
                        Label("Scan QR code", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canImport)
                    Button("Paste configuration") { importSheet = .paste }
                        .font(.footnote)
                        .disabled(!canImport)

                    controls

                    if let err = vpn.lastError {
                        Text(err).font(.caption).foregroundColor(.red)
                    }

                    DisclosureGroup("Log", isExpanded: $showLog) { logView }
                }
                .padding()
            }
            .navigationTitle("FreeTurn")
            .onAppear { control.start(); startLogPolling() }
            .onDisappear { logTimer?.invalidate(); control.stop() }
            .onChange(of: scenePhase) { phase in
                if phase == .active { control.start() } else if phase == .background { control.stop() }
            }
            .sheet(item: $exportFile) { item in
                LogShareSheet(url: item.url)
            }
            .sheet(item: $importSheet, onDismiss: reviewImport) { source in
                switch source {
                case .camera: QRScanner(onResult: receiveImport)
                case .paste: PasteConfigurationView(onResult: receiveImport)
                }
            }
            .confirmationDialog(pendingImport?.title ?? "Import configuration?", isPresented: $confirmImport,
                                titleVisibility: .visible) {
                Button("Import", action: applyImport)
                Button("Cancel", role: .cancel) { pendingImport = nil }
            } message: { Text(pendingImport?.message ?? "") }
            .alert("Configuration not imported", isPresented: $showImportError) {
                Button("OK", role: .cancel) {}
            } message: { Text(importError) }
            .sheet(isPresented: $showVKSignIn) {
                VKSignInView { session in
                    vpn.start(freeturnLink: freeturnLink, vkLink: vkLink, clientId: clientId, vkSession: session)
                }
            }
            .confirmationDialog("Stop this VPN to open VK?", isPresented: $confirmPauseForSignIn, titleVisibility: .visible) {
                Button("Stop VPN and sign in") { presentVKSignIn() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("If you cancel on the VK page after stopping, the VPN stays off. You can start it again from FreeTurn.")
            }
            .onChange(of: vpn.coreState) { state in
                if state == "connected" && connectionInput?.requiresVKAccount == true {
                    vkSessionUsedByTunnel = true
                }
                if state == "auth_required" { vkSessionUsedByTunnel = false }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func receiveImport(_ text: String) {
        importText = text
        importSheet = nil
    }

    private func showError(_ message: String) {
        importError = message
        showImportError = true
    }

    private func reviewImport() {
        defer { importText = nil }
        guard let importText, canImport else { return }
        guard let payload = ConfigurationImport(importText) else {
            showError("Use a FreeTurn link, a VK Calls or WorkSpace invite, or a WireGuard configuration.")
            return
        }
        if case .wireGuard(let config) = payload, !VPNController.canImportWireGuard(config) {
            showError("Use a valid WireGuard or AmneziaWG profile with IPv4 tunnel routes and an IP:port endpoint for each peer.")
            return
        }
        pendingImport = payload
        confirmImport = true
    }

    private func applyImport() {
        defer { pendingImport = nil }
        guard let pendingImport, canImport else { return }
        switch pendingImport {
        case .wireGuard(let config):
            guard ImportedWireGuardStore.save(config) else {
                showError("Could not save the WireGuard profile in Keychain.")
                return
            }
            wireGuard = config
        case .share(let link):
            guard ImportedWireGuardStore.remove() else {
                showError("Could not switch from the current WireGuard profile.")
                return
            }
            wireGuard = nil
            if freeturnLink != link { vkLink = "" }
            freeturnLink = link
        case .call(let invite):
            guard ImportedWireGuardStore.remove() else {
                showError("Could not switch from the current WireGuard profile.")
                return
            }
            wireGuard = nil
            if ConnectionInput.usesDirectShare(freeturnLink) { freeturnLink = "" }
            vkLink = invite
        }
    }

    private func startLogPolling() {
        refreshLog()
        logTimer?.invalidate()
        logTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            refreshLog()
        }
    }

    private func refreshLog() {
        vpn.fetchLog()
        vpn.syncFromControl()
        // Live lines come from the channel; the durable file is used after VPN stops.
        let fileLog = control.connected ? "" :
            (durableLogURL == SharedLog.fileURL ? SharedLog.readTail() : AppLogArchive.readTail())
        if control.connected {
            // The control channel is authoritative while it is up: it streams new lines and
            // sends a full snapshot on every (re)connect, so the UI never shows a stale file.
            logText = control.logText.isEmpty ? "No log yet.\n\n" + vpn.diagnostics : control.logText
        } else if !fileLog.isEmpty {
            logText = fileLog
        } else if !vpn.remoteLog.isEmpty {
            logText = vpn.remoteLog
        } else {
            logText = "No log yet.\n\n" + vpn.diagnostics
        }
        vpn.updateStreams(logText: logText)
        captchaURL = control.connected
            ? control.captcha
            : (vpn.remoteCaptcha ?? SharedLog.captchaURL)
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let url = durableLogURL, url == SharedLog.fileURL {
                    Button {
                        exportFile = LogExport(url: url)
                    } label: {
                        Label("Export full log", systemImage: "square.and.arrow.up")
                    }.font(.caption)
                } else if let url = durableLogURL {
                    Button {
                        exportFile = LogExport(url: url)
                    } label: {
                        Label("Export received log", systemImage: "square.and.arrow.up")
                    }.font(.caption)
                }
                Spacer()
                Button("Reconnect") { control.send("reconnect") }.font(.caption)
                Button("Clear") {
                    control.send("clear")
                    control.clearLocalLog()
                    SharedLog.clear()
                    AppLogArchive.clear()
                    vpn.remoteLog = ""
                    refreshLog()
                }.font(.caption)
                Button("Refresh") { refreshLog() }.font(.caption)
            }
            ScrollView {
                Text(logText)
                    .font(.system(.caption2, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 300)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(.top, 8)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if vpn.active && vpn.coreState == "auth_required" {
                Text("VK needs you to sign in again. FreeTurn stops the waiting tunnel before opening VK.")
                    .font(.footnote).foregroundColor(.secondary)
                Button { confirmPauseForSignIn = true } label: {
                    Label("Sign in to VK and reconnect", systemImage: "person.crop.circle.badge.exclamationmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStart || preparingVKSignIn)
            }
            if vpn.active {
                Button(role: .destructive) { vpn.stop() } label: {
                    Label("Stop VPN", systemImage: "bolt.slash.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(preparingVKSignIn)
            } else {
                Button {
                    if let wireGuard {
                        vpn.startWireGuard(wireGuard)
                    } else if connectionInput?.requiresVKAccount != true || vkSessionUsedByTunnel {
                        vpn.start(freeturnLink: freeturnLink, vkLink: vkLink, clientId: clientId)
                    } else {
                        presentVKSignIn()
                    }
                } label: {
                    Label("Start VPN", systemImage: "bolt.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStart || !vpn.ready || vpn.starting || preparingVKSignIn)
                if connectionInput?.requiresVKAccount == true && vkSessionUsedByTunnel {
                    Button("Sign in with another VK account", action: presentVKSignIn)
                        .disabled(!canStart || !vpn.ready || vpn.starting || preparingVKSignIn)
                }
            }
        }
    }

    private func presentVKSignIn() {
        guard canStart, vpn.ready, !preparingVKSignIn, !vpn.starting else { return }
        preparingVKSignIn = true
        Task { @MainActor in
            defer { preparingVKSignIn = false }
            if await vpn.prepareVKSignIn() { showVKSignIn = true }
        }
    }

    private func field(title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .textFieldStyle(.roundedBorder)
                .disabled(vpn.active)
        }
    }

    private var statusHeader: some View {
        HStack {
            Circle()
                .fill(vpn.status == "Connected" ? Color.green : (vpn.active ? Color.orange : Color.gray))
                .frame(width: 12, height: 12)
            Text(vpn.active && vpn.coreState == "auth_required" ? "VK sign-in required" : vpn.status)
                .font(.headline)
            Spacer()
            if vpn.active && vpn.totalStreams > 0 {
                Text("\(vpn.streams)/\(vpn.totalStreams)")
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundColor(vpn.streams == vpn.totalStreams ? .secondary : .orange)
            }
        }
    }
}

#Preview {
    ContentView()
}

private struct LogExport: Identifiable {
    let id = UUID()
    let url: URL
}

private struct LogShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct PasteConfigurationView: View {
    let onResult: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Paste a FreeTurn link, call invite, or a WireGuard configuration.")
                    .font(.footnote).foregroundColor(.secondary)
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .accessibilityLabel("Configuration")
            }
            .padding()
            .navigationTitle("Paste configuration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { onResult(text) }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
