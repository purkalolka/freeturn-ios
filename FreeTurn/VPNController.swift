import Foundation
import NetworkExtension
import Network
import Combine
import Mobile
import WidgetKit

@MainActor
final class VPNController: ObservableObject {
    @Published var status: String = "Disconnected"
    @Published var active = false
    @Published var lastError: String?
    @Published var remoteLog = ""
    @Published var remoteCaptcha: String?
    @Published var streams = 0
    @Published var extBuild = "unknown"
    @Published var ipcStatus = "not queried yet"
    @Published var totalStreams = 0
    @Published var extGroup = "unknown"
    @Published private(set) var coreState = "idle"
    @Published private(set) var starting = false
    @Published private(set) var ready = false
    private var enableOnDemandAfterConnect = false
    private var onDemandTask: Task<Void, Never>?
    private var ipcStreamsAt: Date?

    private var manager: NETunnelProviderManager?
    /// Derived from the real bundle id so it survives re-signing with a different one.
    private let extensionBundleId = (Bundle.main.bundleIdentifier ?? "com.purkalolka.freeturn") + ".tunnel"

    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(statusChanged),
            name: .NEVPNStatusDidChange, object: nil)
        Task { await load() }
    }

    private func load() async {
        let managers = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        // Never edit or stop an unrelated tunnel manager if this app is re-signed.
        manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == extensionBundleId }
        refreshStatus()
        ready = true
    }

    /// Builds the relay+tunnel JSON config from the freeturn:// share link and the VK call
    /// link (the Go core does the parsing), then starts the system VPN via the
    /// packet-tunnel extension.
    func start(freeturnLink: String, vkLink: String, clientId: String, vkSession: VKSessionInput? = nil) {
        guard ready, !active, !starting else { return }
        guard let input = ConnectionInput(shareLink: freeturnLink, callLink: vkLink) else {
            lastError = "Use a FreeTurn share link with a matching VK Calls or VK WorkSpace invite."
            return
        }
        var err: NSError?
        let parsedJSON = MobileConfigFromLink(input.shareLink, input.callArgument, clientId, &err)
        if let err = err {
            lastError = Redactor.redact(err.localizedDescription)
            return
        }
        guard let configJSON = input.normalizedCoreJSON(parsedJSON) else {
            lastError = "The share link could not be translated for the selected connection mode."
            return
        }
        let validation = MobileValidateConfig(configJSON)
        guard validation.isEmpty else {
            lastError = Redactor.redact(validation)
            return
        }
        guard let data = configJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxy = obj["proxy"] as? [String: Any], proxy["mode"] as? String == "udp",
              let tunnel = obj["tunnel"] as? [String: Any],
              let tunnelMode = tunnel["mode"] as? String,
              tunnelMode == "wg" || tunnelMode == "awg",
              let wgText = tunnel["config"] as? String, !wgText.isEmpty else {
            lastError = "The share link must contain a UDP WireGuard or AmneziaWG tunnel."
            return
        }
        launch(configJSON: configJSON, wgText: wgText, mtu: tunnel["mtu"] as? Int ?? 1280,
               options: input.requiresVKAccount ? (vkSession?.startOptions ?? [:]) : [:])
    }

    /// The pinned direct API accepts literal IP endpoints only. Check it before
    /// saving a scanned profile; never show parser errors that can echo raw lines.
    static func canImportWireGuard(_ text: String) -> Bool {
        var error: NSError?
        guard let params = MobileParseTunnelConfig(text, 0, &error),
              params.addresses.split(separator: ",").contains(where: { !$0.contains(":") }),
              params.allowedIPs.split(separator: ",").contains(where: { !$0.contains(":") })
        else { return false }
        let endpoints = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let content = line.prefix(while: { $0 != "#" && $0 != ";" })
            guard let equals = content.firstIndex(of: "="),
                  content[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "endpoint"
            else { return nil }
            return content[content.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        let peers = text.split(whereSeparator: \.isNewline).filter {
            $0.prefix(while: { $0 != "#" && $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased() == "[peer]"
        }
        return !endpoints.isEmpty && endpoints.count == peers.count && endpoints.allSatisfy { endpoint in
            guard let colon = endpoint.lastIndex(of: ":"),
                  let port = UInt16(endpoint[endpoint.index(after: colon)...]), port > 0 else { return false }
            let host = String(endpoint[..<colon])
            if host.hasPrefix("[") && host.hasSuffix("]") {
                return IPv6Address(String(host.dropFirst().dropLast())) != nil
            }
            return IPv4Address(host) != nil
        }
    }

    func startWireGuard(_ text: String) {
        guard ready, !active, !starting else { return }
        guard Self.canImportWireGuard(text) else {
            lastError = "Use a WireGuard profile with an IPv4 tunnel address and an IP:port endpoint for each peer."
            return
        }
        launch(configJSON: nil, wgText: text, mtu: 0, options: [:])
    }

    private func launch(configJSON: String?, wgText: String, mtu: Int, options: [String: NSObject]) {
        lastError = nil
        coreState = "connecting"
        starting = true

        Task {
            defer { starting = false }
            let m = manager ?? NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = extensionBundleId
            proto.serverAddress = configJSON == nil ? "WireGuard Direct" : "FreeTurn"
            var providerConfig: [String: Any] = [
                "wgText": wgText,
                "mtu": mtu,
                "appGroups": SharedLog.profileAppGroups().sorted(),
                // The control channel does not need app groups at all; the token only stops a
                // stale listener from another install from being mistaken for this one.
                "controlToken": ControlClient.shared.token,
                "beaconToken": ControlClient.shared.token,
            ]
            if let configJSON { providerConfig["configJSON"] = configJSON }
            else { providerConfig["rawWireGuard"] = true }
            proto.providerConfiguration = providerConfig
            m.protocolConfiguration = proto
            m.localizedDescription = "FreeTurn"
            m.isEnabled = true
            // Bring the tunnel back by itself after a crash, jetsam or reboot: an extension
            // cannot restart its own process, and without an on-demand rule iOS leaves the
            // VPN down until the user opens the app again.
            // Don't let iOS race ahead of this explicit start (with its optional
            // VK session and failure-marker reset). Arm on-demand after core success.
            enableOnDemandAfterConnect = true
            m.isOnDemandEnabled = false
            let keepAlive = NEOnDemandRuleConnect()
            keepAlive.interfaceTypeMatch = .any
            m.onDemandRules = [keepAlive]
            do {
                try await m.saveToPreferences()
                try await m.loadFromPreferences()
                self.manager = m
                var options = options
                options["freeTurnUserInitiated"] = NSNumber(value: true)
                try m.connection.startVPNTunnel(options: options)
            } catch {
                enableOnDemandAfterConnect = false
                coreState = "idle"
                let message = Redactor.redact(error.localizedDescription)
                self.status = "Error: \(message)"
                self.lastError = message
            }
        }
    }

    /// Pulls the extension's in-memory log over IPC (works without a shared App Group).
    func fetchLog() {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            ipcStatus = "no tunnel session"
            return
        }
        guard session.status != .disconnected, session.status != .invalid else {
            ipcStatus = "tunnel not running"
            return
        }
        do {
            try session.sendProviderMessage(Data([1])) { [weak self] reply in
                Task { @MainActor in
                    guard self?.manager?.connection === session,
                          session.status != .disconnected, session.status != .invalid else { return }
                    guard let reply = reply else { self?.ipcStatus = "extension replied with nothing"; return }
                    guard let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: String] else {
                        self?.ipcStatus = "unreadable reply (\(reply.count) bytes)"
                        return
                    }
                    self?.remoteLog = obj["log"] ?? ""
                    let c = obj["captcha"] ?? ""
                    self?.remoteCaptcha = c.isEmpty ? nil : c
                    if let state = obj["state"], self?.control.connected != true {
                        self?.updateCoreState(state)
                    }
                    self?.streams = Int(obj["streams"] ?? "") ?? 0
                    self?.totalStreams = Int(obj["total"] ?? "") ?? 0
                    self?.ipcStreamsAt = obj["total"] != nil ? Date() : nil
                    self?.extGroup = obj["group"] ?? "?"
                    self?.extBuild = obj["build"] ?? "?"
                    self?.ipcStatus = "ok, extension log \(self?.remoteLog.count ?? 0) chars, streams \(self?.streams ?? 0)/\(self?.totalStreams ?? 0)"
                }
            }
        } catch {
            ipcStatus = "send failed: \(error.localizedDescription)"
        }
    }

    /// Picks the stream counter source: fresh IPC reply, then the fresh loopback control
    /// channel, then the last "[STATE] ... streams=X/Y" line of the log. Called once a second
    /// by the Log view (main thread).
    func updateStreams(logText: String) {
        guard status == "Connected" || status == "Connecting…" else {
            streams = 0; totalStreams = 0
            return
        }
        if let at = ipcStreamsAt, Date().timeIntervalSince(at) < 6 { return }
        if control.connected, let age = control.age, age < Int(ControlConfig.staleAfter) {
            streams = control.streams
            totalStreams = control.total
            return
        }
        if let r = logText.range(of: "[STATE]", options: .backwards) {
            let line = logText[r.upperBound...].prefix { $0 != "\n" }
            if let m = line.range(of: #"streams=(\d+)/(\d+)"#, options: .regularExpression) {
                let nums = line[m].dropFirst("streams=".count).split(separator: "/").compactMap { Int($0) }
                if nums.count == 2 { streams = nums[0]; totalStreams = nums[1] }
            }
        }
    }

    /// Copies the control-channel state into the published fields the UI already observes.
    /// Called from the same one-second refresh as fetchLog so both fallbacks stay in sync.
    func syncFromControl() {
        guard control.connected else { return }
        extBuild = control.extBuild
        // The control channel is authoritative while it is up, including "captcha cleared".
        remoteCaptcha = control.captcha
        updateCoreState(control.tunnelState)
    }

    private func updateCoreState(_ state: String) {
        guard active && state != "?" else { return }
        coreState = state
        guard state == "connected", enableOnDemandAfterConnect, let m = manager else { return }
        enableOnDemandAfterConnect = false
        onDemandTask = Task {
            do {
                m.isOnDemandEnabled = true
                try await m.saveToPreferences()
            } catch {
                m.isOnDemandEnabled = false
                lastError = "Connected, but automatic reconnection could not be enabled."
            }
        }
    }

    var controlStatus: String {
        if control.connected {
            return "connected on \(control.port.map(String.init) ?? "?") (age \(control.age ?? -1)s)"
        }
        return control.status
    }

    private var control: ControlClient { ControlClient.shared }
    private var appBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }

    private var verdict: String {
        if control.connected {
            if control.extBuild != appBuild { return "build mismatch (app \(appBuild), ext \(control.extBuild))" }
            return ipcStatus.hasPrefix("ok") ? "ok" : "ok (IPC unavailable, using control channel)"
        }
        if SharedLog.fileSize > 0 { return "control channel down (\(control.status)), using file log" }
        if AppLogArchive.fileSize > 0 { return "control channel down (\(control.status)), using received log" }
        return "no control channel (\(control.status)) and no file log"
    }

    var diagnostics: String {
        let raw: String
        if let c = manager?.connection {
            raw = ["invalid", "disconnected", "connecting", "connected", "reasserting", "disconnecting"][min(max(c.status.rawValue, 0), 5)]
        } else {
            raw = "no VPN configuration saved"
        }
        let extBuildShown = extBuild != "unknown" ? extBuild : (control.extBuild != "unknown" ? control.extBuild : "unknown")
        return SharedLog.diagnostics + """

        ext group: \(extGroup)
        extension: \(extensionBundleId)
        vpn status: \(raw)
        app build: \(appBuild)
        extension build: \(extBuildShown)
        tunnel state: \(control.tunnelState)
        control channel: \(controlStatus)
        control error: \(control.lastError ?? "none")
        extension link: \(ipcStatus)
        last error: \(lastError ?? "none")
        verdict: \(verdict)
        """
    }

    func stop() {
        Task { _ = await disableOnDemandAndStop() }
    }

    /// The app's WebKit traffic would go through the waiting/rejected tunnel.
    /// Sign in on the ordinary network only after iOS confirms this VPN stopped.
    func prepareVKSignIn() async -> Bool {
        guard ready, !starting, await disableOnDemandAndStop() else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while let connection = manager?.connection,
              connection.status != .disconnected && connection.status != .invalid {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                lastError = "VPN did not stop in time. Stop it and try VK sign-in again."
                return false
            }
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return false }
        }
        return true
    }

    private func disableOnDemandAndStop() async -> Bool {
        enableOnDemandAfterConnect = false
        await onDemandTask?.value
        onDemandTask = nil
        guard let m = manager else { return true }
        if m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            do {
                try await m.saveToPreferences()
            } catch {
                m.isOnDemandEnabled = true
                lastError = "Could not disable automatic reconnection. Try stopping VPN again."
                return false
            }
        }
        m.connection.stopVPNTunnel()
        return true
    }

    @objc private func statusChanged() { refreshStatus() }

    private func refreshStatus() {
        defer {
            if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: "FreeTurnToggle") }
        }
        guard let conn = manager?.connection else { active = false; status = "Disconnected"; return }
        switch conn.status {
        case .connected:     status = "Connected";     active = true
        case .connecting:    status = "Connecting…";   active = true
        case .disconnecting: status = "Disconnecting…"; active = true
        case .reasserting:   status = "Reasserting…";  active = true
        default:             status = "Disconnected";  active = false
        }
        if conn.status == .disconnected || conn.status == .invalid {
            streams = 0; totalStreams = 0
            coreState = "idle"
        }
        if conn.status == .disconnected, #available(iOS 16.0, *) {
            conn.fetchLastDisconnectError { [weak self] err in
                guard let err = err else { return }
                Task { @MainActor in self?.lastError = err.localizedDescription }
            }
        }
    }
}
