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

        // The mobile ABI also returns up=true with these defaults when its
        // device stats read fails. Never use that zero as a counter baseline.
        var hasPeerStats: Bool {
            rxBytes >= 0 && txBytes >= 0 && (rxBytes > 0 || txBytes > 0 || handshakeAge >= 0)
        }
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
        // A single 148-byte handshake initiation on a settled path is not application demand.
        var stationaryDemandMinTXBytes: Int64 = 256
        // Cover two normal (10 s) WG sampling intervals, but not sparse keepalives.
        var demandWindow: TimeInterval = 20
        var sampleMaxAge: TimeInterval = 4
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
    var sampleWireGuard: (() -> TunnelSample?)?
    var wakeWithDemand: (() -> Void)?
    var pathLog: ((String) -> Void)?

    private let monotonicNow: () -> TimeInterval
    private let jitter: () -> Double
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         jitter: @escaping () -> Double = { Double.random(in: 0.85...1.15) }) {
        monotonicNow = now
        self.jitter = jitter
    }

    private(set) var phase: Phase = .idle
    private var isRecovering: Bool { progressPhase == .recovering || progressPhase == .backingOff }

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

    private enum Origin: String {
        case stationary, handoff, manual
    }

    /// Keep a capped byte count in a short interval. Relay and WG counters are
    /// separate observations of traffic and must never be added together.
    private struct TXWindow {
        var started: TimeInterval?
        var bytes: Int64 = 0

        mutating func add(_ delta: Int64, now: TimeInterval, window: TimeInterval,
                          minimum: Int64, singleMinimum: Int64 = 0) -> Bool {
            guard delta > 0 else { return false }
            if started.map({ now - $0 > window }) ?? true {
                started = now
                bytes = 0
            }
            let first = bytes == 0
            bytes += min(delta, minimum - bytes)
            return bytes >= minimum && (!first || delta >= singleMinimum)
        }
    }

    private var episodeID: UInt64 = 0
    private var verifying: Origin?
    private var proofBoundary: TimeInterval = 0
    private var rebindSettlesAt: TimeInterval?
    private var previousSample: TunnelSample?
    private var latestEpoch: UInt64?
    private var nextLog: TimeInterval = 0
    private var wgTX = TXWindow()
    private var relayTX = TXWindow()
    private var demandSince: TimeInterval?
    private var lastDemandAt: TimeInterval?
    private var peerReplyAt: TimeInterval?
    private var proof = ""
    private var needsBaseline = true
    private var lastTickWall: TimeInterval?
    private var wakeProbeUntil: TimeInterval?

    var samplesWireGuardFrequently: Bool {
        pendingPath != nil || verifying != nil || demandSince != nil || wakeProbeUntil != nil
    }

    /// The OS must deliver ordinary packets while a usable relay awaits proof.
    func shouldReassert(_ snapshot: Snapshot) -> Bool {
        if phase == .offline { return true }
        let usableRelay = verifying != nil && snapshot.state == "connected" && snapshot.streams > 0
        return (phase == .recovering || phase == .backingOff || phase == .waitingForPath) && !usableRelay
    }

    private var startedAt: TimeInterval = 0
    private var last = Snapshot(state: "connecting")
    private var streamsChangedAt: TimeInterval = 0
    private var inboundAt: TimeInterval?
    private var connectingSince: TimeInterval?
    private var recoveringSince: TimeInterval?
    private var lastProgressAt: TimeInterval?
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
        episodeID = 0
        verifying = nil
        latestEpoch = nil
        lastTickWall = nil
        needsBaseline = true
        rebindSettlesAt = nil
        resetEvidence()
        wakeProbeUntil = nil
        startedAt = activeTime
        last = Snapshot(state: "connecting")
        streamsChangedAt = startedAt
        connectingSince = nil
        recoveringSince = nil
        lastProgressAt = nil
        resetLadder()
        lastTriggerAt = -.infinity
        setProgress(.idle, "")
    }

    func stop() {
        running = false
        pendingPath = nil
        lastPathKey = nil
        verifying = nil
        wakeProbeUntil = nil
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

    func noteWake(afterLongSleep: Bool = false) {
        guard running else { return }
        sleeping = false
        updatePause()
        needsBaseline = true
        if afterLongSleep && pausedAt == nil && verifying == nil {
            wakeProbeUntil = activeTime + policy.demandWindow
        }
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
        } else {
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
        trigger(.reconnect, reason: path ?? reason, now: now, origin: path == nil ? .manual : .handoff)
    }

    // MARK: - Observe

    func tick(_ snapshot: Snapshot) {
        guard running, progressPhase != .failed else { return }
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
        switch snapshot.state {
        case "auth_required": userPause = .authentication
        case "captcha": userPause = .captcha
        default: userPause = nil
        }
        updatePause()
        guard pausedAt == nil else { return }

        let now = activeTime
        let wall = monotonicNow()
        if needsBaseline || lastTickWall.map({ wall - $0 > policy.demandWindow }) == true {
            // A timer can be suspended without a tick between sleep and wake.
            // Baseline both counter families before attributing any new bytes.
            resetEvidence()
            readBaseline()
            streamsChangedAt = now
            connectingSince = nil
            last = snapshot
            needsBaseline = false
        }
        lastTickWall = wall
        let relayReset = snapshot.txTotal < last.txTotal || snapshot.rxTotal < last.rxTotal
        let relayDelta = relayReset ? 0 : snapshot.txTotal - last.txTotal
        let relayRX = !relayReset && snapshot.rxTotal > last.rxTotal
        if relayRX { inboundAt = now }
        if relayReset {
            relayTX = TXWindow()
            inboundAt = nil
        }
        if let settles = rebindSettlesAt, wall < settles,
           snapshot.streams < last.streams || (last.state == "connected" && snapshot.state == "connecting") {
            rebindSettlesAt = wall
        }
        if snapshot.streams != last.streams { streamsChangedAt = now }
        if snapshot.state == "connecting" { connectingSince = connectingSince ?? now }
        else { connectingSince = nil }
        if isRecovering && (snapshot.streams > last.streams || relayRX) { lastProgressAt = now }
        last = snapshot

        observeTraffic(snapshot, now: now, wall: wall, relayDelta: relayDelta, relayRX: relayRX)

        // Supersede work on an old interface, without refunding retries or
        // interrupting a scheduled backoff or exhausted-path cooldown.
        if let path = pendingPath, progressPhase != .waitingForPath,
           progressPhase != .backingOff, now - lastTriggerAt >= 3 {
            pendingPath = nil
            trigger(.reconnect, reason: path, now: now, origin: .handoff)
            return
        }

        if let origin = verifying, pendingPath == nil, snapshot.streams > 0,
           let reply = peerReplyAt, now - reply <= policy.sampleMaxAge {
            pathLog?("source=\(origin.rawValue) episode=\(episodeID) confirmed proof=\(proof) relay=\(snapshot.streams)/\(snapshot.total)")
            verifying = nil
            rebindSettlesAt = nil
            recoveringSince = nil
            resetLadder()
            markHealthy(snapshot)
            return
        }

        if let until = wakeProbeUntil {
            if now > until || verifying != nil || peerReplyAt != nil {
                wakeProbeUntil = nil
            } else if demandSince != nil && pendingPath == nil {
                wakeProbeUntil = nil
                wakeWithDemand?()
            }
        }

        switch progressPhase {
        case .recovering:
            checkRecovery(snapshot, now: now)
            return
        case .backingOff:
            guard let until = backoffUntil, let next = pendingAction, now >= until else { return }
            // A stationary traffic fault must still have recent demand. Sleep
            // or idle time cannot spend a queued retry on a usable relay.
            if next != .exhausted, verifying == .stationary, pendingPath == nil, snapshot.streams > 0 {
                guard let since = demandSince, now - since >= policy.pathTrafficDeadline else { return }
            }
            let path = pendingPath
            if next != .exhausted, path != nil {
                pendingPath = nil
                episodeID &+= 1
            }
            perform(next, reason: path ?? "after backoff", now: now,
                    origin: path == nil ? (verifying ?? .stationary) : .handoff)
            return
        case .waitingForPath:
            guard let until = exhaustedUntil, now >= until else { return }
            if let path = pendingPath {
                pendingPath = nil
                resetLadder()
                trigger(.reconnect, reason: path, now: now, origin: .handoff)
            } else if verifying == .stationary, let demand = demandSince,
                      demand >= until, now - demand >= policy.pathTrafficDeadline {
                // A new burst after cooldown gets a new budget. Continuous TX
                // from the exhausted episode cannot buy repeated hard restarts.
                resetLadder()
                trigger(.reconnect, reason: "outbound traffic unanswered after cooldown",
                        now: now, origin: .stationary)
            }
            return
        default:
            break
        }

        if verifying != nil {
            if let since = demandSince, now - since >= policy.pathTrafficDeadline {
                scheduleRetry(snapshot, now: now, reason: "no WireGuard response to traffic")
            } else if snapshot.streams == 0 {
                // A previously usable relay disappeared while waiting for traffic.
                recoveringSince = now
                setProgress(.recovering, "waiting for a live relay")
            }
            return
        }

        if snapshot.state == "idle" {
            if now - startedAt >= 10 { trigger(.hard, reason: "session ended", now: now) }
            return
        }
        if snapshot.state == "connecting" {
            if let since = connectingSince, now - since >= policy.connectingGrace,
               snapshot.streams == 0 || demandSince != nil {
                trigger(.reconnect, reason: "stuck connecting \(Int(now - since))s", now: now)
            }
            return
        }
        guard snapshot.state == "connected" else { return }

        let stalled = now - streamsChangedAt
        if let since = demandSince, now - since >= policy.blackholeGrace {
            let recentRelayRX = inboundAt.map { now - $0 < policy.partialGrace } ?? false
            let severe = snapshot.streams <= snapshot.total / 2 && stalled >= policy.severeGrace && !recentRelayRX
            let reason = severe ? "most relay streams stalled with traffic" : "outbound traffic without a WireGuard reply"
            trigger(.reconnect, reason: reason, now: now)
            return
        }

        guard snapshot.total > 0 else { return }
        if snapshot.streams == 0 && stalled >= policy.emptyGrace {
            trigger(.reconnect, reason: "no live streams", now: now)
        } else if snapshot.streams > 0 && peerReplyAt != nil {
            markHealthy(snapshot)
        } else {
            setProgress(.waiting, "relay \(snapshot.streams)/\(snapshot.total); awaiting WireGuard traffic")
        }
    }

    // MARK: - Decide

    private func trigger(_ preferred: Action, reason: String, now: TimeInterval,
                         origin: Origin = .stationary) {
        guard now - lastTriggerAt >= 3 else { return }
        episodeID &+= 1
        let action = allowedAction(last.state == "idle" ? .hard : preferred)
        if action == .exhausted && origin == .handoff { pendingPath = reason }
        perform(action, reason: reason, now: now, origin: origin)
    }

    private func allowedAction(_ preferred: Action) -> Action {
        if preferred == .reconnect && reconnectAttempts < policy.maxReconnect { return .reconnect }
        if hardAttempts < policy.maxHard { return .hard }
        return .exhausted
    }

    private func perform(_ action: Action, reason: String, now: TimeInterval,
                         origin: Origin) {
        lastTriggerAt = now
        pendingAction = nil
        backoffUntil = nil
        if action == .exhausted {
            exhaustedUntil = now + policy.exhaustedCooldown
            setProgress(.waitingForPath, "retry budget exhausted: \(reason); waiting for a settled path or traffic")
            return
        }

        verifying = origin
        nextLog = now
        lastAction = action
        recoveringSince = now
        lastProgressAt = now
        streamsChangedAt = now
        if action == .reconnect { reconnectAttempts += 1 } else { hardAttempts += 1 }
        let demand = "wgDemandBytes=\(wgTX.bytes) relayDemandBytes=\(relayTX.bytes)"
        pathLog?("source=\(origin.rawValue) episode=\(episodeID) action=\(action.rawValue) reason=\(reason) relay=\(last.streams)/\(last.total) soft=\(reconnectAttempts) hard=\(hardAttempts) \(demand)")
        setProgress(.recovering, "\(action.rawValue): \(reason)")
        if action == .reconnect { reconnect?(reason) } else { hardRecovery?(reason) }
        resetEvidence()
        // MobileReconnect queues work and exposes no soft generation ID. On a
        // stationary path require evidence after a relay transition or settle interval.
        rebindSettlesAt = origin == .stationary && action == .reconnect ? proofBoundary + policy.recoverySettle : nil
        readBaseline()
    }

    private func checkRecovery(_ snapshot: Snapshot, now: TimeInterval) {
        guard let since = recoveringSince else { return }
        if let demand = demandSince, now - demand >= policy.pathTrafficDeadline {
            scheduleRetry(snapshot, now: now, reason: "no WireGuard response to traffic")
        } else if verifying == .manual {
            // Keep the explicit reconnect's existing progress and absolute timeouts.
            if now - since >= policy.recoveryMaxDuration ||
                now - (lastProgressAt ?? since) >= policy.recoveryDeadline {
                scheduleRetry(snapshot, now: now, reason: "recovery deadline")
            }
        } else if demandSince == nil, snapshot.streams > 0, now - since >= policy.recoverySettle {
            setProgress(.waiting, "relay \(snapshot.streams)/\(snapshot.total); waiting for WireGuard traffic")
        } else if now - since >= policy.recoveryMaxDuration ||
                    (snapshot.streams == 0 && now - since >= policy.recoveryDeadline) {
            scheduleRetry(snapshot, now: now, reason: "WireGuard verification deadline")
        }
    }

    private func observeTraffic(_ snapshot: Snapshot, now: TimeInterval, wall: TimeInterval,
                                relayDelta: Int64, relayRX: Bool) {
        if let lastDemandAt, now - lastDemandAt > policy.demandWindow { clearDemand() }

        var rx: Int64 = 0
        var tx: Int64 = 0
        var reply: String?
        var replyAt = now
        var sampleStatus = "wgStats=unavailable"
        var hasCurrentWG = false
        if let sample = snapshot.tunnel, sample.hasPeerStats {
            sampleStatus = "wgStats=ignored"
            if sample.sampledAt <= wall, wall - sample.sampledAt <= policy.sampleMaxAge,
               sample.sampledAt > proofBoundary, sample.epoch >= (latestEpoch ?? 0),
               sample.sampledAt > (previousSample?.sampledAt ?? -.infinity) {
                hasCurrentWG = true
                let previous = previousSample
                let newEpoch = latestEpoch.map { $0 != sample.epoch } ?? false
                let countersReset = previous.map { sample.rxBytes < $0.rxBytes || sample.txBytes < $0.txBytes } ?? false
                if newEpoch || countersReset {
                    clearDemand()
                    peerReplyAt = nil
                    proofBoundary = sample.sampledAt
                } else if let previous, sample.sampledAt - previous.sampledAt <= policy.demandWindow {
                    rx = sample.rxBytes - previous.rxBytes
                    tx = sample.txBytes - previous.txBytes
                }
                // Go truncates age to seconds. Both bounds keep an aging cached
                // handshake from repeatedly clearing unanswered outbound traffic.
                let eligibleAfter = max(proofBoundary, rebindSettlesAt ?? proofBoundary)
                let handshake = sample.sampledAt - Double(sample.handshakeAge)
                let oldHandshake = previous.flatMap { $0.handshakeAge >= 0 && $0.epoch == sample.epoch
                    ? $0.sampledAt - Double($0.handshakeAge) : nil }
                if sample.handshakeAge >= 0, Double(sample.handshakeAge) <= policy.demandWindow,
                   handshake - 1 > eligibleAfter,
                   handshake - 1 > (oldHandshake ?? -.infinity) {
                    reply = "fresh-handshake"
                } else if rx > 0, let previous, previous.sampledAt >= eligibleAfter {
                    reply = "wireguard-rx"
                }
                replyAt = now - (wall - sample.sampledAt)
                previousSample = sample
                latestEpoch = sample.epoch
                sampleStatus = "wgRx=\(sample.rxBytes) wgTx=\(sample.txBytes) wgRxDelta=\(rx) wgTxDelta=\(tx) wgEpoch=\(sample.epoch) handshakeAge=\(sample.handshakeAge)"
            }
        }

        if let reply {
            proof = reply
            peerReplyAt = replyAt
            clearDemand()
        } else {
            // TURN can exchange control packets while WG receives nothing. Its
            // counters may indicate demand, but only WG can confirm a peer reply.
            let minimum = verifying == .handoff ? policy.pathDemandMinTXBytes : policy.stationaryDemandMinTXBytes
            // A lone 148-byte handshake initiation is ambiguous, including on a handoff.
            let wgDemand = wgTX.add(tx, now: now, window: policy.demandWindow,
                                    minimum: minimum, singleMinimum: 149)
            let useRelay = verifying == nil
                ? (!relayRX || snapshot.handshakeAge > policy.handshakeStale)
                : !hasCurrentWG || snapshot.handshakeAge > policy.handshakeStale
            if !useRelay { relayTX = TXWindow() }
            let relayDemand = useRelay && relayTX.add(relayDelta, now: now, window: policy.demandWindow,
                                                      minimum: policy.blackholeMinTxBytes)
            if wgDemand || relayDemand {
                demandSince = demandSince ?? now
                lastDemandAt = now
            }
        }

        if let origin = verifying, now >= nextLog {
            let sinceDemand = demandSince.map { String(Int(now - $0)) } ?? "none"
            pathLog?("source=\(origin.rawValue) episode=\(episodeID) phase=\(phase.rawValue) relay=\(snapshot.streams)/\(snapshot.total) relayTxDelta=\(relayDelta) relayRxProgress=\(relayRX) \(sampleStatus) demandAge=\(sinceDemand)")
            nextLog = now + 10
        }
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

    private func markHealthy(_ snapshot: Snapshot) {
        setProgress(.healthy, "WireGuard peer replied; relay \(snapshot.streams)/\(snapshot.total)")
    }

    private func resetLadder() {
        reconnectAttempts = 0
        hardAttempts = 0
        pendingAction = nil
        backoffUntil = nil
        exhaustedUntil = nil
    }

    private func clearDemand() {
        wgTX = TXWindow()
        relayTX = TXWindow()
        demandSince = nil
        lastDemandAt = nil
    }

    private func resetEvidence() {
        clearDemand()
        previousSample = nil
        peerReplyAt = nil
        proofBoundary = monotonicNow()
        inboundAt = nil
    }

    /// Synchronously read counters after a command or a resume boundary. This
    /// reading is only a baseline, including when it contains a recent handshake.
    private func readBaseline() {
        guard let sample = sampleWireGuard?(), sample.hasPeerStats, sample.sampledAt >= proofBoundary,
              sample.sampledAt <= monotonicNow(), sample.epoch >= (latestEpoch ?? 0) else { return }
        previousSample = sample
        latestEpoch = sample.epoch
    }

    private func updatePause() {
        let paused = !online || sleeping || userPause != nil
        if paused && pausedAt == nil {
            pausedAt = monotonicNow()
            wakeProbeUntil = nil
            needsBaseline = true
        } else if !paused, let since = pausedAt {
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
