import Foundation

/// Runs in the packet-tunnel extension, not in the app. Core 5.1 owns retries for each
/// relay stream; the extension recycles the whole path only for persistent failures,
/// then escalates to a bounded hard restart. All calls are on the provider's work queue.
final class RecoveryController {
    struct TunnelSample {
        var epoch: UInt64
        var sampledAt: TimeInterval
        var rxBytes: Int64
        var txBytes: Int64
        var handshakeAge: Int64
    }

    struct Snapshot {
        var state = "idle"
        var streams = 0
        var total = 0
        var rxTotal: Int64 = 0
        var txTotal: Int64 = 0
        var rxRate: Int64 = 0
        var txRate: Int64 = 0
        /// Seconds since the last WireGuard handshake, -1 if unavailable.
        var handshakeAge: Int64 = -1
        var tunnel: TunnelSample?
    }

    enum Phase: String {
        case idle, healthy, waiting, recovering, backingOff, waitingForPath, offline, authentication, captcha, failed
    }

    struct Policy {
        var emptyGrace: TimeInterval = 3
        var severeGrace: TimeInterval = 10
        var partialGrace: TimeInterval = 20
        var blackholeGrace: TimeInterval = 8
        var blackholeMinTxBytes: Int64 = 4096
        var recoveryDeadline: TimeInterval = 75
        var recoveryMaxDuration: TimeInterval = 150
        var exhaustedCooldown: TimeInterval = 120
        var maxBackoff: TimeInterval = 120
        var recoverySettle: TimeInterval = 10
        var pathTrafficDeadline: TimeInterval = 12
        var pathDemandMinTXBytes: Int64 = 128
        var healthyReset: TimeInterval = 300
        var connectingGrace: TimeInterval = 180
        var handshakeStale: Int64 = 140
        var backoff: [TimeInterval] = [5, 15, 30, 60, 120]
        var maxReconnect = 2
        var maxHard = 2
    }

    private enum Action: String {
        case reconnect, hard, exhausted
    }

    var policy = Policy()
    /// Rebuild TURN allocations or rebind the direct core; keep the TUN and peer keys.
    var reconnect: ((String) -> Void)?
    /// Stop the Go session and start it on a fresh duplicate of the provider's TUN fd.
    var hardRecovery: ((String) -> Void)?
    /// Only a core-reported error may cancel the tunnel and persist a failure marker.
    var coreFailed: ((String) -> Void)?
    var phaseChanged: ((Phase, String) -> Void)?
    var pathLog: ((String) -> Void)?

    private let monotonicNow: () -> TimeInterval
    private let jitter: () -> Double
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         jitter: @escaping () -> Double = { Double.random(in: 0.85...1.15) }) {
        monotonicNow = now
        self.jitter = jitter
    }

    private(set) var phase: Phase = .idle
    var isRecovering: Bool { progressPhase == .recovering || progressPhase == .backingOff }
    var canProbeOnWake: Bool { running && pausedAt == nil && !isRecovering && phase != .failed && phase != .waitingForPath }

    private var running = false
    private var online = true
    private var sleeping = false
    private var userPause: Phase?
    private var pausedAt: TimeInterval?
    private var pausedDuration: TimeInterval = 0
    private var activeTime: TimeInterval { (pausedAt ?? monotonicNow()) - pausedDuration }
    private var progressPhase: Phase = .idle
    private var progressDetail = ""
    private var pendingPath: String?
    private var lastPathKey: String?
    private var pathID: UInt64 = 0
    private var pathProbe: PathProbe?
    private var lastTunnelSample: TunnelSample?
    var samplesWireGuardFrequently: Bool { pendingPath != nil || pathProbe != nil }
    var isCheckingPath: Bool { pathProbe != nil }

    private struct PathProbe {
        var startedWall: TimeInterval
        var previous: TunnelSample?
        var demandSince: TimeInterval?
        var proof: String?
        var nextLog: TimeInterval
    }

    private var startedAt: TimeInterval = 0
    private var last = Snapshot(state: "connecting")
    private var streamsChangedAt: TimeInterval = 0
    private var inboundAt: TimeInterval?
    private var demandAt: TimeInterval?
    private var unansweredAt: TimeInterval?
    private var unansweredBytes: Int64 = 0
    private var connectingSince: TimeInterval?
    private var healthySince: TimeInterval?
    private var recoveringSince: TimeInterval?
    private var lastProgressAt: TimeInterval?
    private var recoverySawChange = false
    private var backoffUntil: TimeInterval?
    private var pendingAction: Action?
    private var exhaustedUntil: TimeInterval?
    private var reconnectAttempts = 0
    private var hardAttempts = 0
    private var lastAction: Action = .reconnect
    private var lastTriggerAt: TimeInterval = -.infinity

    func start() {
        running = true
        online = true
        sleeping = false
        userPause = nil
        pausedAt = nil
        pausedDuration = 0
        pendingPath = nil
        lastPathKey = nil
        pathID = 0
        pathProbe = nil
        lastTunnelSample = nil
        startedAt = activeTime
        last = Snapshot(state: "connecting")
        streamsChangedAt = startedAt
        inboundAt = nil
        clearDemand()
        connectingSince = nil
        healthySince = nil
        recoveringSince = nil
        lastProgressAt = nil
        recoverySawChange = false
        resetLadder()
        lastTriggerAt = -.infinity
        setProgress(.idle, "")
    }

    func stop() {
        running = false
        pendingPath = nil
        lastPathKey = nil
        pathProbe = nil
        lastTunnelSample = nil
        sleeping = false
        userPause = nil
        pausedAt = nil
        online = true
        resetLadder()
        setProgress(.idle, "")
    }

    /// Keep attempts and backoff intact while the OS suspends the extension. A resumed
    /// timer must not take the time spent asleep for evidence that the tunnel is stalled.
    func noteSleep() {
        guard running else { return }
        sleeping = true
        updatePause()
    }

    func noteWake() {
        guard running else { return }
        sleeping = false
        updatePause()
        streamsChangedAt = activeTime
        clearDemand()
    }

    /// Called only for a settled physical-path availability event. Returning on the
    /// same Wi-Fi/cellular interface after a loss still invalidates the old sockets.
    func noteConnectivity(_ available: Bool) {
        guard running, online != available else { return }
        online = available
        updatePause()
        if available {
            pendingPath = "physical network restored"
            streamsChangedAt = activeTime
            clearDemand()
        } else {
            // An offline period is not health and doesn't repay the retry budget.
            healthySince = nil
            lastPathKey = nil
        }
    }

    func notePathChange(_ key: String) {
        guard running, progressPhase != .failed, lastPathKey != key else { return }
        lastPathKey = key
        pendingPath = "network path \(key)"
        pathLog?("settled \(key); phase=\(phase.rawValue)")
    }

    func requestSoftRecovery(_ reason: String) {
        guard running, pausedAt == nil, !isRecovering, progressPhase != .failed else { return }
        let now = activeTime
        guard now - lastTriggerAt >= 3 else { return }
        if progressPhase == .waitingForPath {
            guard let until = exhaustedUntil, now >= until else { return }
            resetLadder()
        }
        // A manual reconnect still verifies the newest pending path, if any.
        let path = pendingPath
        pendingPath = nil
        if path != nil { pathID &+= 1 }
        trigger(.reconnect, reason: path ?? reason, now: now, path: path)
    }

    // MARK: - Observe

    func tick(_ snapshot: Snapshot) {
        guard running, progressPhase != .failed else { return }
        if let sample = snapshot.tunnel { lastTunnelSample = sample }
        // A terminal core error is not stalled transport. Android stops here instead
        // of restarting credentials or the same invalid session in a loop.
        if snapshot.state == "error" {
            userPause = nil
            pendingPath = nil
            resetLadder()
            let reason = "core reported a terminal error"
            setProgress(.failed, "giving up: \(reason)")
            coreFailed?(reason)
            return
        }
        let wasPaused = pausedAt != nil
        switch snapshot.state {
        case "auth_required": userPause = .authentication
        case "captcha": userPause = .captcha
        default: userPause = nil
        }
        updatePause()
        if wasPaused, pausedAt == nil, progressPhase == .recovering,
           snapshot.state == "connected", last.state != "connected" {
            // A real core transition while the user was authenticating is progress,
            // not the unchanged pre-reconnect snapshot.
            recoverySawChange = true
            lastProgressAt = activeTime
        }
        if wasPaused || pausedAt != nil {
            // The core can still retry or change counters while we're paused. Rebase;
            // otherwise its offline/authorization bytes masquerade as fresh progress.
            last = snapshot
            streamsChangedAt = activeTime
            clearDemand()
            connectingSince = nil
            // Do not attribute samples taken during sleep, offline, or auth.
            if var probe = pathProbe {
                probe.previous = snapshot.tunnel
                probe.startedWall = monotonicNow()
                probe.demandSince = nil
                probe.proof = nil
                pathProbe = probe
            }
        }
        guard pausedAt == nil else { return }

        let now = activeTime
        let rxGrew = snapshot.rxTotal > last.rxTotal
        let streamsGrew = snapshot.streams > last.streams
        let txDelta = snapshot.txTotal >= last.txTotal ? snapshot.txTotal - last.txTotal : 0
        if snapshot.streams != last.streams { streamsChangedAt = now }
        if snapshot.rxTotal < last.rxTotal || snapshot.txTotal < last.txTotal {
            inboundAt = nil
            clearDemand()
        }
        if rxGrew {
            inboundAt = now
            unansweredBytes = 0
            unansweredAt = nil
        } else if txDelta > 0 {
            unansweredAt = unansweredAt ?? now
            unansweredBytes += min(txDelta, Int64.max - unansweredBytes)
        }
        if txDelta > 0 || snapshot.txRate > 0 { demandAt = now }
        let demand = demandAt.map { now - $0 < 60 } ?? false
        if snapshot.state == "connecting" { connectingSince = connectingSince ?? now }
        else { connectingSince = nil }

        if progressPhase == .recovering {
            if streamsGrew || rxGrew { lastProgressAt = now }
            if snapshot.state != "connected" || snapshot.streams < last.streams || rxGrew {
                recoverySawChange = true
            }
        }
        last = snapshot

        // Supersede work on an old interface, without refunding retries or
        // interrupting a scheduled backoff or exhausted-path cooldown.
        if let path = pendingPath, progressPhase != .waitingForPath,
           progressPhase != .backingOff, now - lastTriggerAt >= 3 {
            pendingPath = nil
            pathID &+= 1
            if isRecovering { pathLog?("path=\(pathID) supersedes previous recovery") }
            trigger(.reconnect, reason: path, now: now, path: path)
            return
        }

        if pathProbe != nil {
            observePathTraffic(snapshot, now: now, relayTX: txDelta, relayRX: rxGrew)
            if let proof = pathProbe?.proof, snapshot.streams > 0, pendingPath == nil {
                pathLog?("path=\(pathID) confirmed proof=\(proof) relay=\(snapshot.streams)/\(snapshot.total)")
                pathProbe = nil
                recoveringSince = nil
                resetLadder()
                markHealthy(snapshot, now: now)
                return
            }
            if progressPhase == .waiting, let demand = pathProbe?.demandSince,
               now - demand >= policy.pathTrafficDeadline {
                scheduleRetry(snapshot, now: now, reason: "no WireGuard response to traffic")
                return
            }
        }

        switch progressPhase {
        case .recovering:
            checkRecovery(snapshot, now: now)
            return
        case .backingOff:
            guard let until = backoffUntil, let next = pendingAction else { return }
            // If the core healed by itself during backoff, don't interrupt it.
            if pathProbe == nil && pendingPath == nil && isConverged(snapshot) && rxGrew {
                resetLadder()
                markHealthy(snapshot, now: now)
            } else if now >= until {
                pendingAction = nil
                backoffUntil = nil
                let path = pendingPath
                pendingPath = nil
                if path != nil { pathID &+= 1 }
                perform(next, reason: path ?? "after backoff", now: now, path: path)
            }
            return
        case .waitingForPath:
            // Keep the extension alive. Core redial can still restore traffic,
            // but path flaps cannot spend a new budget during the cooldown.
            if pathProbe == nil && pendingPath == nil && isConverged(snapshot) && rxGrew {
                resetLadder()
                markHealthy(snapshot, now: now)
            } else if let until = exhaustedUntil, now >= until, let path = pendingPath {
                pendingPath = nil
                resetLadder()
                pathID &+= 1
                trigger(.reconnect, reason: path, now: now, path: path)
            }
            return
        default:
            break
        }

        // Idle paths stay usable for the first packet without claiming recovery.
        if pathProbe != nil, progressPhase == .waiting, snapshot.streams > 0 { return }
        if snapshot.state == "idle" {
            if now - startedAt >= 10 { trigger(.hard, reason: "session ended", now: now) }
            return
        }
        if snapshot.state == "connecting" {
            // Direct WireGuard can report 1/1 while waiting for the first real traffic
            // to initiate a handshake. Don't force idle direct peers into a restart loop.
            if let since = connectingSince, now - since >= policy.connectingGrace,
               snapshot.streams == 0 || demand {
                trigger(.reconnect, reason: "stuck connecting \(Int(now - since))s", now: now)
            }
            return
        }
        guard snapshot.state == "connected" else { return }

        if unansweredBytes >= policy.blackholeMinTxBytes, let since = unansweredAt,
           now - since >= policy.blackholeGrace {
            trigger(.reconnect, reason: "tx \(unansweredBytes)B without rx for \(Int(now - since))s", now: now)
            return
        }

        if isConverged(snapshot) {
            if snapshot.handshakeAge > policy.handshakeStale && demand {
                trigger(.reconnect, reason: "stale handshake with traffic", now: now)
            } else {
                markHealthy(snapshot, now: now)
            }
            return
        }
        healthySince = nil
        guard snapshot.total > 0 else { return }

        let inboundRecently = inboundAt.map { now - $0 < policy.partialGrace } ?? false
        let stalled = now - streamsChangedAt
        if snapshot.streams == 0 && stalled >= policy.emptyGrace {
            trigger(.reconnect, reason: "no live streams", now: now)
        } else if snapshot.streams <= snapshot.total / 2 && stalled >= policy.severeGrace,
                  demand && !inboundRecently {
            trigger(.reconnect, reason: "most relay streams stalled with traffic", now: now)
        } else {
            // A missing stream alone isn't a reason to interrupt the streams that work.
            setProgress(.waiting, "core redial pending; \(snapshot.streams)/\(snapshot.total) streams")
        }
    }

    // MARK: - Decide

    private func trigger(_ preferred: Action, reason: String, now: TimeInterval, path: String? = nil) {
        guard now - lastTriggerAt >= 3 else { return }
        let needsHard = last.state == "idle"
        perform(allowedAction(needsHard ? .hard : preferred), reason: reason, now: now, path: path)
    }

    private func allowedAction(_ preferred: Action) -> Action {
        if preferred == .reconnect && reconnectAttempts < policy.maxReconnect { return .reconnect }
        if hardAttempts < policy.maxHard { return .hard }
        return .exhausted
    }

    private func perform(_ action: Action, reason: String, now: TimeInterval, path: String? = nil) {
        lastTriggerAt = now
        if action == .exhausted {
            pendingPath = path
            exhaustedUntil = now + policy.exhaustedCooldown
            setProgress(.waitingForPath, "retry budget exhausted: \(reason); waiting for a settled path or traffic")
            return
        }

        if path != nil || pathProbe != nil {
            pathProbe = PathProbe(startedWall: monotonicNow(), previous: lastTunnelSample,
                                  demandSince: nil, proof: nil, nextLog: now)
            pathLog?("path=\(pathID) action=\(action.rawValue) reason=\(reason) relay=\(last.streams)/\(last.total) soft=\(reconnectAttempts) hard=\(hardAttempts)")
        }
        lastAction = action
        recoveringSince = now
        lastProgressAt = now
        recoverySawChange = false
        healthySince = nil
        streamsChangedAt = now
        clearDemand()
        setProgress(.recovering, "\(action.rawValue): \(reason)")
        if action == .reconnect {
            reconnectAttempts += 1
            reconnect?(reason)
        } else {
            hardAttempts += 1
            hardRecovery?(reason)
        }
    }

    private func checkRecovery(_ snapshot: Snapshot, now: TimeInterval) {
        guard let since = recoveringSince else { return }
        if let probe = pathProbe {
            if let demand = probe.demandSince, now - demand >= policy.pathTrafficDeadline {
                scheduleRetry(snapshot, now: now, reason: "no WireGuard response to traffic")
            } else if probe.demandSince == nil, snapshot.streams > 0, now - since >= policy.recoverySettle {
                setProgress(.waiting, "relay \(snapshot.streams)/\(snapshot.total); waiting for WireGuard traffic")
            } else if now - since >= policy.recoveryMaxDuration ||
                        (snapshot.streams == 0 && now - since >= policy.recoveryDeadline) {
                scheduleRetry(snapshot, now: now, reason: "path validation deadline")
            }
            return
        }
        // Immediately after the request, an old healthy snapshot can still be in the
        // core. It takes actual transition or inbound progress before calling it fixed.
        if pendingPath == nil, isConverged(snapshot), recoverySawChange, now - since >= policy.recoverySettle {
            recoveringSince = nil
            // A confirmed new generation recovered; only count consecutive failures.
            resetLadder()
            markHealthy(snapshot, now: now)
            return
        }
        guard now - since >= policy.recoveryMaxDuration ||
                now - max(since, lastProgressAt ?? since) >= policy.recoveryDeadline else { return }
        scheduleRetry(snapshot, now: now, reason: "recovery deadline")
    }

    private func observePathTraffic(_ snapshot: Snapshot, now: TimeInterval, relayTX: Int64, relayRX: Bool) {
        guard var probe = pathProbe else { return }
        var rxDelta: Int64 = 0
        var txDelta: Int64 = 0
        if let sample = snapshot.tunnel, sample.sampledAt > probe.startedWall {
            if let previous = probe.previous, previous.epoch == sample.epoch {
                if sample.rxBytes >= previous.rxBytes { rxDelta = sample.rxBytes - previous.rxBytes }
                if sample.txBytes >= previous.txBytes { txDelta = sample.txBytes - previous.txBytes }
            }
            // Go truncates age to seconds: use the conservative lower bound.
            if sample.handshakeAge >= 0,
               sample.sampledAt - Double(sample.handshakeAge) - 1 > probe.startedWall {
                probe.proof = "fresh-handshake"
            } else if rxDelta > 0 {
                probe.proof = "wireguard-rx"
            }
            probe.previous = sample
        }
        if txDelta >= policy.pathDemandMinTXBytes ||
            (snapshot.tunnel == nil && relayTX >= policy.blackholeMinTxBytes) {
            probe.demandSince = probe.demandSince ?? now
        }
        if now >= probe.nextLog {
            let sinceDemand = probe.demandSince.map { String(Int(now - $0)) } ?? "none"
            let evidence = snapshot.tunnel.map { "wgRx=\($0.rxBytes) wgTx=\($0.txBytes) wgRxDelta=\(rxDelta) wgTxDelta=\(txDelta) wgEpoch=\($0.epoch) handshakeAge=\($0.handshakeAge)" } ?? "wgStats=unavailable"
            pathLog?("path=\(pathID) phase=\(phase.rawValue) relay=\(snapshot.streams)/\(snapshot.total) relayTxDelta=\(relayTX) relayRxProgress=\(relayRX) \(evidence) demandAge=\(sinceDemand)")
            probe.nextLog = now + 10
        }
        pathProbe = probe
    }

    private func scheduleRetry(_ snapshot: Snapshot, now: TimeInterval, reason: String) {
        recoveringSince = nil
        let preferred: Action = lastAction == .hard || snapshot.state == "idle"
            ? .hard : .reconnect
        let next = allowedAction(preferred)
        let attempts = reconnectAttempts + hardAttempts
        let position = max(0, min(attempts - 1, policy.backoff.count - 1))
        let base = policy.backoff.isEmpty ? 0 : policy.backoff[position]
        let delay = min(policy.maxBackoff, max(0, base * jitter()))
        pendingAction = next
        backoffUntil = now + delay
        setProgress(.backingOff, "\(next.rawValue) in \(Int(delay))s: \(reason)")
    }

    private func isConverged(_ snapshot: Snapshot) -> Bool {
        snapshot.state == "connected" && snapshot.total > 0 && snapshot.streams >= snapshot.total
    }

    private func markHealthy(_ snapshot: Snapshot, now: TimeInterval) {
        let since = healthySince ?? now
        healthySince = since
        if now - since >= policy.healthyReset { resetLadder() }
        setProgress(.healthy, "streams \(snapshot.streams)/\(snapshot.total)")
    }

    private func resetLadder() {
        reconnectAttempts = 0
        hardAttempts = 0
        pendingAction = nil
        backoffUntil = nil
        exhaustedUntil = nil
    }

    private func clearDemand() {
        unansweredAt = nil
        unansweredBytes = 0
        demandAt = nil
    }

    private func updatePause() {
        let paused = !online || sleeping || userPause != nil
        if paused && pausedAt == nil { pausedAt = monotonicNow() }
        else if !paused, let since = pausedAt {
            pausedDuration += max(0, monotonicNow() - since)
            pausedAt = nil
        }
        publishPhase()
    }

    private func setProgress(_ next: Phase, _ detail: String) {
        progressPhase = next
        progressDetail = detail
        publishPhase()
    }

    private var lastDetail = ""
    private func publishPhase() {
        let next: Phase
        let detail: String
        if progressPhase == .failed {
            next = .failed
            detail = progressDetail
        } else if let userPause {
            next = userPause
            detail = userPause == .authentication ? "VK sign-in required" : "manual verification pending"
        } else if !online {
            next = .offline
            detail = "physical network unavailable"
        } else {
            next = progressPhase
            detail = progressDetail
        }
        guard next != phase || detail != lastDetail else { return }
        phase = next
        lastDetail = detail
        phaseChanged?(next, detail)
    }
}
