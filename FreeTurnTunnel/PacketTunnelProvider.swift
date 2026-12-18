import NetworkExtension
import Darwin
import CryptoKit
import Mobile
import UserNotifications
import Network
import WidgetKit

/// System VPN entry point. The Go core (Mobile.xcframework) runs WireGuard/AmneziaWG
/// entirely in-process, talking to the TURN relay through an in-memory pipe — there is
/// no local loopback socket to exclude from the tunnel, unlike a separate relay process.
///
/// The extension owns recovery: the app is suspended almost immediately after it leaves
/// the foreground, so nothing outside this process can notice a dead relay or a stale
/// session (see `RecoveryController`).
class PacketTunnelProvider: NEPacketTunnelProvider {

    // The provider callbacks arrive on different queues. Keep start, restart, route
    // callbacks and stop in order on one queue; never let a late callback revive a stop.
    private var started = false
    private var sessionGeneration: UInt64 = 0
    private var applyingSettings = false
    private var pendingStart: ((Error?) -> Void)?
    private var deferredStart: (options: [String: NSObject]?, completion: (Error?) -> Void)?
    /// Raw provider tun descriptor. The core gets a `dup()` of it, so stopping the
    /// session does not invalidate the descriptor a restart needs.
    private var rawTunFD: Int32?
    private var configJSON = ""
    private var configIdentity = ""
    private var rawWireGuard: (text: String, mtu: Int)?
    private var memTicks = 0
    private var cachedHandshakeAge: Int64 = -1

    private let control = ControlServer()
    private let recovery = RecoveryController()
    private let workQueue = DispatchQueue(label: "freeturn.work")
    private var healthTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var observingDefaultPath = false
    private enum PhysicalPath: Equatable {
        case available(String)
        case unavailable
        case unknown
    }
    private var stablePath: PhysicalPath?
    private var latestPath: PhysicalPath = .unknown
    private var pendingPathCheck: DispatchWorkItem?
    private var pathCheckGeneration: UInt64 = 0
    private var pathWarmupUntil: DispatchTime = .now()
    private var lastHealthTick: Date?
    private var lastSleepAt: Date?
    private var eventSink: TunnelEventSink?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        workQueue.async {
            self.startTunnelOnQueue(options: options, completionHandler: completionHandler)
        }
    }

    private func startTunnelOnQueue(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let userInitiated = (options?["freeTurnUserInitiated"] as? NSNumber)?.boolValue == true
        if applyingSettings {
            if !userInitiated {
                // Starting on demand and a manual start can both arrive during
                // route setup. The passive request must not replace the explicit
                // options (including a fresh account session) of the real start.
                if let current = pendingStart {
                    pendingStart = { error in current(error); completionHandler(error) }
                    return
                }
                if let next = deferredStart {
                    deferredStart = (next.options, { error in next.completion(error); completionHandler(error) })
                    return
                }
            }
            if pendingStart != nil {
                finishPendingStart(Self.cancelledStart)
                teardownRuntime()
            }
            deferredStart?.completion(Self.cancelledStart)
            deferredStart = (options, completionHandler)
            return
        }
        let conf = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration ?? [:]
        let appGroups = (conf["appGroups"] as? [String] ?? []).sorted()
        // Our own profile may list no groups (signer quirk); then use a group from the app's profile
        // that this process can actually open: derived group first, else sorted-first, same as the app.
        if SharedLog.profileAppGroups().isEmpty,
           let g = ([SharedLog.groupID] + appGroups).first(where: {
               appGroups.contains($0) && FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
           }) {
            SharedLog.groupOverride = g
        }
        // The system can call startTunnel again for a tunnel it considers alive. Reuse the
        // running Go session for the same config; otherwise the old timers leak and
        // MobileStartTunnel fails with "already running".
        let configJSON = conf["configJSON"] as? String
        let isRawWireGuard = conf["rawWireGuard"] as? Bool == true
        guard isRawWireGuard != (configJSON != nil),
              let wgText = conf["wgText"] as? String,
              let mtu = conf["mtu"] as? Int else {
            SharedLog.write("[EXT] ERROR missing provider configuration")
            completionHandler(NSError(domain: "FreeTurn", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "missing provider configuration"]))
            return
        }
        let identity = configJSON ?? "raw-wg:\(mtu):\(wgText)"
        // On-demand is for process death, not for endlessly retrying a terminal
        // provider/config error. Consume a failure marker only on a user start.
        if let marker = Self.terminalMarkerURL {
            if userInitiated {
                try? FileManager.default.removeItem(at: marker)
            } else if (try? String(contentsOf: marker, encoding: .utf8)) == Self.configFingerprint(identity) {
                completionHandler(Self.terminalError)
                return
            }
        }
        if started && identity == configIdentity {
            if !isRawWireGuard && userInitiated && VKSessionInput.hasInput(options) {
                do { try VKSessionStore.prepare(startOptions: options) }
                catch { completionHandler(error); return }
            }
            SharedLog.write("[EXT] startTunnel re-entered, reusing the running session")
            completionHandler(nil)
            return
        }
        if started {
            SharedLog.write("[EXT] startTunnel re-entered with a new config, restarting session")
            teardownRuntime()
        }
        do {
            // Transient NetworkExtension options can carry a freshly authorised session.
            // Set the sandbox state directory even when iOS starts the provider itself.
            if !isRawWireGuard { try VKSessionStore.prepare(startOptions: options) }
        } catch {
            completionHandler(error)
            return
        }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        self.configJSON = configJSON ?? ""
        configIdentity = identity
        rawWireGuard = isRawWireGuard ? (wgText, mtu) : nil

        // The loopback control channel stays available to differently signed extensions.
        let controlServer = control
        SharedLog.onWrite = { [weak controlServer] line, offset in
            controlServer?.appendLog(line, offset: offset)
        }
        SharedLog.onClear = { [weak controlServer] in controlServer?.broadcastClear() }
        control.start(token: conf["controlToken"] as? String ?? conf["beaconToken"] as? String ?? "",
                      onReconnect: { [weak self] in self?.requestRecovery(reason: "app request", generation: generation) },
                      onWake: { [weak self] in
                          self?.workQueue.async { [weak self] in
                              guard let self, self.sessionGeneration == generation else { return }
                              self.handleWake()
                          }
                      })
        SharedLog.captchaURL = nil
        MobileTuneForExtension()
        SharedLog.write("[EXT] ----- new VPN session -----")
        SharedLog.write("[EXT] startTunnel called, build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"), group \(SharedLog.groupID)")
        SharedLog.write("[EXT] config loaded, mtu=\(mtu)")

        var paramsErr: NSError?
        guard let params = MobileParseTunnelConfig(wgText, mtu, &paramsErr) else {
            SharedLog.write("[EXT] ERROR unable to parse tunnel config")
            teardownRuntime()
            completionHandler(NSError(domain: "FreeTurn", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "failed to parse tunnel config"]))
            return
        }
        SharedLog.write("[EXT] parsed tunnel params: addr=\(params.addresses) dns=\(params.dns) mtu=\(params.mtu)")

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let addrList = params.addresses.split(separator: ",").map(String.init)
        var v4Addrs: [String] = []
        var v4Masks: [String] = []
        for a in addrList {
            let parts = a.split(separator: "/")
            guard parts.count == 2, !parts[0].contains(":"), let prefix = Int(parts[1]), (0...32).contains(prefix) else { continue }
            v4Addrs.append(String(parts[0]))
            v4Masks.append(cidrToMask(prefix))
        }
        if v4Addrs.isEmpty {
            teardownRuntime()
            completionHandler(NSError(domain: "FreeTurn", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "no tunnel addresses"]))
            return
        }
        let ipv4 = NEIPv4Settings(addresses: v4Addrs, subnetMasks: v4Masks)

        let allowedList = params.allowedIPs.split(separator: ",").map(String.init)
        var routes: [NEIPv4Route] = []
        for a in allowedList {
            let parts = a.split(separator: "/")
            guard parts.count == 2, !parts[0].contains(":"), let prefix = Int(parts[1]), (0...32).contains(prefix) else { continue }
            routes.append(NEIPv4Route(destinationAddress: String(parts[0]), subnetMask: cidrToMask(prefix)))
        }
        if isRawWireGuard && routes.isEmpty {
            teardownRuntime()
            completionHandler(NSError(domain: "FreeTurn", code: 7,
                userInfo: [NSLocalizedDescriptionKey: "WireGuard profile has no IPv4 routes"]))
            return
        }
        ipv4.includedRoutes = routes.isEmpty ? [NEIPv4Route.default()] : routes
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: params.mtu > 0 ? params.mtu : (mtu > 0 ? mtu : 1280))

        // IPv6 is intentionally left off the tunnel (same as the Android client): the Go core
        // only speaks IPv4, so routing IPv6 into it black-holes traffic and makes apps wait
        // for a timeout before falling back to IPv4 (slow TikTok and similar).

        var dnsList = params.dns.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        if dnsList.isEmpty {
            dnsList = ["1.1.1.1", "8.8.8.8"]
        }
        let dns = NEDNSSettings(servers: dnsList)
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        pendingStart = completionHandler
        applyingSettings = true
        SharedLog.write("[EXT] applying tunnel network settings...")
        setTunnelNetworkSettings(settings) { error in
            self.workQueue.async {
                self.applyingSettings = false
                if self.sessionGeneration == generation && self.pendingStart != nil {
                    self.startConfiguredTunnel(error: error)
                }
                // A more recent start waited for the OS to finish applying the old
                // network settings. The old callback cannot overwrite its routes.
                if let next = self.deferredStart {
                    self.deferredStart = nil
                    self.startTunnelOnQueue(options: next.options, completionHandler: next.completion)
                }
            }
        }
    }

    private func startConfiguredTunnel(error: Error?) {
        if let error {
            SharedLog.write("[EXT] ERROR setTunnelNetworkSettings: \(error.localizedDescription)")
            failStart(error)
            return
        }
        SharedLog.write("[EXT] network settings applied")

        guard let raw = getTunnelFileDescriptor() else {
            SharedLog.write("[EXT] ERROR could not find tun fd")
            failStart(NSError(domain: "FreeTurn", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "could not find tun file descriptor"]))
            return
        }
        rawTunFD = raw
        SharedLog.write("[EXT] found tun fd=\(raw)")
        guard let goFD = duplicateTunFD() else {
            failStart(NSError(domain: "FreeTurn", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "could not duplicate tun file descriptor"]))
            return
        }

        let sink = TunnelEventSink()
        MobileSetEventSink(sink)
        eventSink = sink

        var startErr: NSError?
        let ok: Bool
        if let direct = rawWireGuard {
            ok = MobileStartDirectTunnel(direct.text, direct.mtu, Int(goFD), &startErr)
        } else {
            ok = MobileStartTunnel(configJSON, Int(goFD), &startErr)
        }
        guard ok else {
            SharedLog.write("[EXT] ERROR unable to start tunnel core")
            if rawWireGuard != nil || startErr == nil {
                startErr = NSError(domain: "FreeTurn", code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Unable to start the tunnel"])
            }
            failStart(startErr!)
            return
        }
        SharedLog.write("[EXT] tunnel core started")

        started = true
        startRecovery()
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: "FreeTurnToggle") }
        startHealthTimer()
        startPathWatch()
        finishPendingStart(nil)
    }

    private static var terminalMarkerURL: URL? {
        let directory = try? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        return directory?.appendingPathComponent("freeturn-terminal-config", isDirectory: false)
    }

    private static func configFingerprint(_ json: String) -> String {
        // Write only a hash to the extension's private container, never the config.
        SHA256.hash(data: Data(json.utf8)).description
    }

    private static var terminalError: NSError {
        NSError(domain: "FreeTurn", code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Tunnel recovery stopped. Open FreeTurn and connect again."])
    }

    private static var cancelledStart: NSError {
        NSError(domain: "FreeTurn", code: 8,
                userInfo: [NSLocalizedDescriptionKey: "Tunnel start superseded or cancelled"])
    }

    private func finishPendingStart(_ error: Error?) {
        let completion = pendingStart
        pendingStart = nil
        completion?(error)
    }

    private func failStart(_ error: Error) {
        teardownRuntime()
        finishPendingStart(error)
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        workQueue.async {
            SharedLog.write("[EXT] stopTunnel reason=\(reason.rawValue)")
            self.finishPendingStart(Self.cancelledStart)
            self.deferredStart?.completion(Self.cancelledStart)
            self.deferredStart = nil
            self.teardownRuntime()
            SharedLog.flush()
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        workQueue.async { [weak self] in
            if let self, self.started {
                self.lastSleepAt = Date()
                self.recovery.noteSleep()
            }
            completionHandler()
        }
    }

    override func wake() {
        SharedLog.write("[EXT] wake")
        workQueue.async { [weak self] in self?.handleWake() }
    }

    private func handleWake() {
        guard started else { return }
        let now = Date()
        let lastActive = lastSleepAt ?? lastHealthTick ?? now
        lastSleepAt = nil
        recovery.noteWake()
        // Android only kicks the core after a deep sleep. A short screen lock
        // should not provoke a 30-second TURN liveness probe while traffic is idle.
        if now.timeIntervalSince(lastActive) >= 60, recovery.canProbeOnWake,
           !isWaitingForUser {
            SharedLog.write("[EXT] wake after \(Int(now.timeIntervalSince(lastActive)))s - probing TURN")
            MobileWake()
        }
    }

    // MARK: - Recovery

    private func startRecovery() {
        recovery.reconnect = { _ in
            // Core 5.1 retries individual streams itself. Here we rebind the whole
            // path only if that did not restore a viable tunnel.
            MobileReconnect()
        }
        recovery.hardRecovery = { [weak self] reason in self?.restartSession(reason: reason) }
        recovery.giveUp = { [weak self] reason in self?.cancelAfterFailure(reason: reason) }
        recovery.phaseChanged = { [weak self] phase, detail in
            SharedLog.write("[RECOVERY] \(phase.rawValue): \(detail)")
            // Report problems on the physical path without creating a second VPN session.
            self?.reasserting = (phase == .recovering || phase == .backingOff || phase == .offline)
        }
        cachedHandshakeAge = -1
        recovery.start()
    }

    private var isWaitingForUser: Bool {
        MobileGetState()?.state == "auth_required" || !SharedLog.snapshotCaptcha().isEmpty
    }

    private func requestRecovery(reason: String, generation: UInt64) {
        workQueue.async { [weak self] in
            guard let self, self.started, self.sessionGeneration == generation, !self.isWaitingForUser else { return }
            self.recovery.requestSoftRecovery(reason)
        }
    }

    /// The Go core serializes the stop/start as well and consumes the duplicated fd.
    /// No async restart lives beyond this command or a later explicit stop.
    private func restartSession(reason: String) {
        guard started, let fd = duplicateTunFD() else { return }
        SharedLog.write("[RECOVERY] hard restart: \(reason)")
        cachedHandshakeAge = -1
        var err: NSError?
        let ok: Bool
        if let direct = rawWireGuard {
            // The core's JSON Restart entry point does not support raw WireGuard.
            MobileStop()
            ok = MobileStartDirectTunnel(direct.text, direct.mtu, Int(fd), &err)
        } else {
            ok = MobileRestart(configJSON, Int(fd), &err)
        }
        SharedLog.write(ok ? "[RECOVERY] hard restart ok" : "[RECOVERY] hard restart failed")
    }

    private func cancelAfterFailure(reason: String) {
        guard started else { return }
        SharedLog.write("[RECOVERY] cancelling tunnel: \(reason)")
        if let marker = Self.terminalMarkerURL {
            do {
                try Self.configFingerprint(configIdentity).write(to: marker, atomically: true, encoding: .utf8)
            } catch {
                SharedLog.write("[RECOVERY] terminal marker could not be saved")
            }
        }
        teardownRuntime()
        cancelTunnelWithError(Self.terminalError)
    }

    private func duplicateTunFD() -> Int32? {
        guard let raw = rawTunFD else {
            SharedLog.write("[EXT] ERROR no raw tun fd to duplicate")
            return nil
        }
        let fd = dup(raw)
        if fd < 0 {
            SharedLog.write("[EXT] ERROR dup(tun fd): errno=\(errno)")
            return nil
        }
        return fd
    }

    private func currentHealth() -> RecoveryController.Snapshot {
        var snapshot = RecoveryController.Snapshot()
        if let st = MobileGetState() {
            snapshot.state = st.state
            snapshot.streams = st.streams
            snapshot.total = st.total
            snapshot.rxTotal = st.rxTotal
            snapshot.txTotal = st.txTotal
            snapshot.rxRate = st.rxRate
            snapshot.txRate = st.txRate
        }
        // A manual captcha is delivered separately in the core ABI. Treat an active
        // prompt as a pause, even when the last stream snapshot still says "connecting".
        if (snapshot.state == "connecting" || snapshot.state == "connected")
            && !SharedLog.snapshotCaptcha().isEmpty {
            snapshot.state = "captcha"
        }
        // Refreshed every fifth tick: MobileTunnelStats does a device-wide IPC read.
        snapshot.handshakeAge = cachedHandshakeAge
        return snapshot
    }

    private func refreshHandshakeAge() {
        guard let st = MobileGetState(), st.streams > 0, let ts = MobileTunnelStats() else {
            cachedHandshakeAge = -1
            return
        }
        cachedHandshakeAge = ts.handshakeAgeSec
    }

    private func startHealthTimer() {
        healthTimer?.cancel()
        // GCD timer: this callback runs on a queue with no active run loop, so Timer would never fire.
        let generation = sessionGeneration
        let t = DispatchSource.makeTimerSource(queue: workQueue)
        t.schedule(deadline: .now() + 1, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self, self.started, self.sessionGeneration == generation else { return }
            self.lastHealthTick = Date()
            self.recovery.tick(self.currentHealth())
            self.memTicks += 1
            if self.memTicks % 5 == 0 {
                self.refreshHandshakeAge()
            }
            if self.memTicks % 30 == 0 {
                SharedLog.write("[MEM] \(MobileMemStats())")
            }
        }
        t.resume()
        healthTimer = t
    }

    // MARK: - Network path

    /// Watch the selected physical path, not the set of possible interfaces. A
    /// background cellular interface appearing beside Wi-Fi must not restart TURN.
    private func startPathWatch() {
        pathMonitor?.cancel()
        cancelPathCheck()
        stablePath = nil
        latestPath = .unknown
        pathWarmupUntil = .now() + 3
        if !observingDefaultPath {
            addObserver(self, forKeyPath: "defaultPath",
                        options: [.initial, .new], context: Self.defaultPathContext)
            observingDefaultPath = true
        }
        let generation = sessionGeneration
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.started, self.sessionGeneration == generation else { return }
            self.latestPath = Self.physicalPath(path)
            self.observePhysicalPath()
        }
        monitor.start(queue: workQueue)
        pathMonitor = monitor
    }

    private static let defaultPathContext = UnsafeMutableRawPointer(bitPattern: 0x46545054)!

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        guard context == Self.defaultPathContext else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        // defaultPath's legacy KVO change is only a signal to resample Network's
        // NWPathMonitor. It is not authoritative physical interface information.
        workQueue.async { [weak self] in self?.observePhysicalPath() }
    }

    private static func physicalPath(_ path: Network.NWPath) -> PhysicalPath {
        guard path.status == .satisfied else { return .unavailable }
        let kinds: [(Network.NWInterface.InterfaceType, String)] = [
            (.wiredEthernet, "ethernet"), (.wifi, "wifi"), (.cellular, "cellular")
        ]
        for (type, name) in kinds where path.usesInterfaceType(type) {
            // The public API has no Android-like network identity or carrier DNS
            // list. A true outage and the watchdog cover same-interface changes.
            let iface = path.availableInterfaces.first { $0.type == type }?.name ?? ""
            return .available(iface.isEmpty ? name : "\(name)|\(iface)")
        }
        return .unknown
    }

    private func observePhysicalPath() {
        guard started, latestPath != .unknown else { return }
        if stablePath == nil {
            if case .available(let key) = latestPath {
                SharedLog.write("[EXT] physical network baseline: \(key)")
                stablePath = latestPath
                return
            }
            // An initial unavailable observation can be a transient route setup
            // artifact. Settle it like a later offline transition.
        }
        if stablePath == latestPath {
            cancelPathCheck()
            return
        }
        guard pendingPathCheck == nil else { return }
        let generation = sessionGeneration
        pathCheckGeneration &+= 1
        let checkGeneration = pathCheckGeneration
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.started, self.sessionGeneration == generation,
                  self.pathCheckGeneration == checkGeneration else { return }
            self.pendingPathCheck = nil
            let previous = self.stablePath
            let settled = self.latestPath
            guard settled != .unknown, settled != previous else { return }
            self.stablePath = settled
            switch settled {
            case .unavailable:
                SharedLog.write("[EXT] physical network unavailable")
                self.recovery.noteConnectivity(false)
            case .available(let key):
                SharedLog.write("[EXT] physical network available: \(key)")
                if previous == .unavailable {
                    self.recovery.noteConnectivity(true)
                } else if previous != nil {
                    self.recovery.notePathChange(key)
                }
            case .unknown:
                break
            }
        }
        pendingPathCheck = check
        // Resample once even if no notification follows warmup. Extra events for a
        // candidate don't push the check back indefinitely.
        workQueue.asyncAfter(deadline: max(.now(), pathWarmupUntil) + 2, execute: check)
    }

    private func cancelPathCheck() {
        pathCheckGeneration &+= 1
        pendingPathCheck?.cancel()
        pendingPathCheck = nil
    }

    // MARK: - App messages

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        var info = SharedLog.snapshot()
        info["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        info["group"] = SharedLog.groupID
        if let st = MobileGetState() {
            info["state"] = st.state
            info["streams"] = String(st.streams)
            info["total"] = String(st.total)
        }
        var data = try? JSONSerialization.data(withJSONObject: info)
        if data == nil {
            // Never reply with nil: the app could not tell that apart from "handler not implemented".
            data = try? JSONSerialization.data(withJSONObject: ["build": info["build"] ?? "?", "error": "log not encodable"])
        }
        completionHandler?(data)
    }

    // MARK: - Teardown

    private func teardownRuntime() {
        sessionGeneration &+= 1
        healthTimer?.cancel()
        healthTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        cancelPathCheck()
        if observingDefaultPath {
            removeObserver(self, forKeyPath: "defaultPath", context: Self.defaultPathContext)
            observingDefaultPath = false
        }
        stablePath = nil
        latestPath = .unknown
        lastHealthTick = nil
        lastSleepAt = nil
        cachedHandshakeAge = -1
        memTicks = 0
        recovery.stop()
        reasserting = false
        control.stop()
        if started {
            started = false
            MobileStop()
        }
        MobileSetEventSink(nil)
        eventSink = nil
        rawTunFD = nil
        configJSON = ""
        configIdentity = ""
        rawWireGuard = nil
        SharedLog.captchaURL = nil
        SharedLog.onWrite = nil
        SharedLog.onClear = nil
    }

    /// Extracts the raw file descriptor backing this extension's utun interface.
    /// NEPacketTunnelFlow does not expose it publicly; every userspace-WireGuard iOS
    /// app (WireGuard, AmneziaWG) relies on this same scan — the interface is a
    /// PF_SYSTEM/SYSPROTO_CONTROL "utun" control socket among the process's open fds.
    private func getTunnelFileDescriptor() -> Int32? {
        var ctlInfo = ctl_info()
        withUnsafeMutablePointer(to: &ctlInfo.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) {
                _ = strcpy($0, "com.apple.net.utun_control")
            }
        }
        for fd: Int32 in 0...1024 {
            var addr = sockaddr_ctl()
            var ret: Int32 = -1
            var len = socklen_t(MemoryLayout.size(ofValue: addr))
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    ret = getpeername(fd, $0, &len)
                }
            }
            if ret != 0 || addr.sc_family != AF_SYSTEM {
                continue
            }
            if ctlInfo.ctl_id == 0 {
                ret = ioctl(fd, FT_CTLIOCGINFO, &ctlInfo)
                if ret != 0 {
                    continue
                }
            }
            if addr.sc_id == ctlInfo.ctl_id {
                return fd
            }
        }
        return nil
    }
}

private func cidrToMask(_ prefix: Int) -> String {
    guard prefix >= 0, prefix <= 32 else { return "255.255.255.255" }
    let mask: UInt32 = prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF
    return "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
}

/// EventSink for the pinned mobile core. Credential callbacks never enter diagnostics.
private final class TunnelEventSink: NSObject, MobileEventSinkProtocol {
    private let notificationLock = NSLock()
    private var authNotified = false
    private var lastNotified: String?

    func onState(_ state: String?, streams: Int, total: Int, errMsg: String?) {
        if state == "connected" {
            notificationLock.lock()
            authNotified = false
            notificationLock.unlock()
        }
        SharedLog.write("[STATE] \(state ?? "?") streams=\(streams)/\(total) err=\(errMsg ?? "")")
    }
    func onLog(_ level: String?, msg: String?, unixMillis: Int64) {
        SharedLog.write("[\((level ?? "log").uppercased())] \(msg ?? "")")
    }
    func onVKAuthRequired() {
        notificationLock.lock()
        let shouldNotify = !authNotified
        authNotified = true
        notificationLock.unlock()
        guard shouldNotify else { return }
        SharedLog.write("[VK Auth] account sign-in required")
        let content = UNMutableNotificationContent()
        content.title = "VK sign-in required"
        content.body = "Open FreeTurn to sign in and reconnect."
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "vk-auth-required", content: content, trigger: nil))
    }

    func onVKCookiesUpdated(_ cookies: String?) {
        // The core persists rotated sessions in the private state directory.
        // Never mirror a Cookie header into the log, notification, or app IPC.
    }

    func onCaptcha(_ url: String?, manual: Bool) {
        notificationLock.lock()
        defer { notificationLock.unlock() }
        // The URL carries a one-time captcha handle: keep it out of the log, the app gets
        // it over the control channel and the system notification.
        SharedLog.write("[CAPTCHA] " + (url == nil || url?.isEmpty == true ? "cleared" : "required"))
        SharedLog.captchaURL = url
        guard let url = url, !url.isEmpty, url != lastNotified else {
            if url == nil || url?.isEmpty == true { lastNotified = nil }
            return
        }
        lastNotified = url
        let content = UNMutableNotificationContent()
        content.title = "VK captcha required"
        content.body = "Tap to solve it in the browser"
        content.sound = .default
        content.userInfo = ["captchaURL": url]
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "captcha", content: content, trigger: nil))
    }
}
