import Foundation

/// Exercises the production controller without Apple frameworks or network access.
/// Usage: sh Tests/run-recovery-tests.sh
@main
enum RecoveryRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private final class Clock {
        var time: TimeInterval = 1_000
    }

    private final class Scenario {
        private let clock = Clock()
        let controller: RecoveryController
        var events: [String] = []
        var log: [String] = []
        private var device: RecoveryController.TunnelSample?
        private(set) var lastSnapshot = RecoveryController.Snapshot()

        init() {
            let time = clock
            controller = RecoveryController(now: { time.time }, jitter: { 1 })
            controller.reconnect = { [weak self] _ in self?.events.append("reconnect") }
            controller.hardRecovery = { [weak self] _ in self?.events.append("hard") }
            controller.coreFailed = { [weak self] _ in self?.events.append("giveUp") }
            controller.wakeWithDemand = { [weak self] in self?.events.append("wake") }
            controller.pathLog = { [weak self] in self?.log.append($0) }
            controller.sampleWireGuard = { [weak self] in
                guard let self, var reading = self.device else { return nil }
                reading.sampledAt = self.clock.time
                return reading
            }
            controller.start()
        }

        func advance(_ seconds: TimeInterval) {
            clock.time += seconds
        }

        func tick(
            _ state: String = "connected", streams: Int = 6, total: Int = 6,
            rx: Int64 = 0, tx: Int64 = 0, rxRate: Int64 = 0, txRate: Int64 = 0,
            handshake: Int64 = -1, wgRX: Int64? = nil, wgTX: Int64 = 0, epoch: UInt64 = 0,
            sampleOffset: TimeInterval = 0
        ) {
            var sample = RecoveryController.Snapshot()
            sample.state = state
            sample.streams = streams
            sample.total = total
            sample.rxTotal = rx
            sample.txTotal = tx
            sample.rxRate = rxRate
            sample.txRate = txRate
            sample.handshakeAge = handshake
            if let wgRX {
                sample.tunnel = .init(epoch: epoch, sampledAt: clock.time + sampleOffset, rxBytes: wgRX,
                                      txBytes: wgTX, handshakeAge: handshake)
            }
            device = sample.tunnel
            lastSnapshot = sample
            controller.tick(sample)
        }
    }

    private static func check(_ pass: Bool, _ why: String) throws {
        if !pass { throw Failure(description: why) }
    }

    private static func healthyIdle() throws {
        let s = Scenario()
        s.tick(handshake: 999)
        s.advance(1_000)
        s.tick(handshake: 999)
        try check(s.controller.phase == .waiting && s.events.isEmpty,
                  "An idle tunnel with only relay readiness waits for traffic without reconnecting")
        s.advance(2)
        s.tick(handshake: 999, wgRX: 100)
        s.advance(2)
        s.tick(handshake: 999, wgRX: 200)
        for _ in 1...100 {
            s.advance(10)
            s.tick(handshake: 999, wgRX: 200)
        }
        try check(s.controller.phase == .healthy && s.events.isEmpty,
                  "An idle peer with prior WireGuard proof must not reconnect for an old handshake")
    }

    private static func partialStall() throws {
        let s = Scenario()
        s.tick()
        s.advance(1)
        s.tick(streams: 5)
        s.advance(19)
        s.tick(streams: 5, wgRX: 1)
        try check(s.events.isEmpty, "A transient missing stream must get the partial grace period")
        s.advance(1)
        s.tick(rx: 8_192, wgRX: 100)
        try check(s.controller.phase == .healthy && s.events.isEmpty,
                  "A timely core redial and restored RX must not restart the session")
    }

    private static func outboundBlackhole() throws {
        let s = Scenario()
        s.tick()
        s.advance(9)
        s.tick(tx: 32, txRate: 32)
        try check(s.events.isEmpty, "A single small request should not count as a black hole")
        s.advance(1)
        s.tick(tx: 8_192, txRate: 8_160)
        s.advance(10)
        s.tick(tx: 16_384, txRate: 8_192)
        try check(s.events == ["reconnect"],
                  "Sustained substantial outbound traffic without inbound must reconnect once")
    }

    private static func progressExtendsDeadline() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 25
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        s.advance(20)
        s.tick(streams: 5, rx: 100)
        s.advance(10)
        s.tick(streams: 5, rx: 100)
        try check(s.controller.phase == .recovering && s.events == ["reconnect"],
                  "Fresh progress must extend the recovery deadline")
        s.advance(20)
        s.tick(streams: 5, rx: 100)
        try check(s.controller.phase == .backingOff, "Only lack of progress should enter backoff")
    }

    private static func stopClearsBackoffAndRestartsFresh() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 5
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        s.advance(8)
        s.tick(streams: 4)
        try check(s.controller.phase == .backingOff, "Expected a queued retry")
        s.controller.stop()
        s.advance(500)
        s.tick("error")
        s.controller.noteWake()
        s.controller.notePathChange("cellular|pdp_ip0")
        s.controller.noteConnectivity(false)
        s.controller.noteConnectivity(true)
        s.controller.requestSoftRecovery("manual")
        try check(s.controller.phase == .idle && s.events == ["reconnect"],
                  "Stopping must suppress every late event and queued recovery")
        s.controller.start()
        s.tick()
        s.advance(2)
        s.tick(wgRX: 100)
        s.advance(2)
        s.tick(wgRX: 200)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "Restart must not inherit the previous session's backoff")
    }

    private static func offlineSuspendsRecovery() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 8
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        try check(s.events == ["reconnect"], "Expected to be recovering before network loss")
        s.advance(1)
        s.controller.noteConnectivity(false)
        s.advance(180)
        s.tick("connecting", streams: 0)
        s.controller.requestSoftRecovery("manual while offline")
        try check(s.controller.phase == .offline && s.events == ["reconnect"],
                  "Offline must not allow retries or exhaust the retry budget")
        s.controller.noteConnectivity(true)
        s.tick(streams: 2)
        try check(s.controller.phase == .recovering && s.events == ["reconnect"],
                  "Offline time must not trigger immediate escalation on resume")
    }

    private static func networkReturnStartsOnce() throws {
        let s = Scenario()
        s.tick()
        s.controller.noteConnectivity(false)
        s.advance(80)
        s.tick("connecting", streams: 0)
        try check(s.controller.phase == .offline && s.events.isEmpty,
                  "Health checks must wait while the physical path is unavailable")
        s.controller.noteConnectivity(true)
        s.tick(streams: 5)
        try check(s.events == ["reconnect"], "Network return must trigger one recovery")
        s.controller.noteConnectivity(true)
        s.tick(streams: 5)
        try check(s.events == ["reconnect"], "Repeated online status is not a new return")
    }

    private static func captchaDoesNotRetry() throws {
        let s = Scenario()
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        s.advance(5)
        s.tick("captcha", streams: 0)
        s.advance(200)
        s.tick("captcha", streams: 0)
        s.controller.notePathChange("cellular|pdp_ip0")
        s.controller.noteConnectivity(false)
        s.controller.noteConnectivity(true)
        try check(s.controller.phase == .captcha && s.events == ["reconnect"],
                  "A manual challenge must not trigger background retries")
        s.tick(wgRX: 100)
        try check(s.events == ["reconnect", "reconnect"], "Deferred settled path can reconnect after verification ends")
        s.advance(12)
        s.tick(rx: 8_192, wgRX: 200)
        try check(s.controller.phase == .healthy && s.events == ["reconnect", "reconnect"],
                  "Only fresh WireGuard RX on the latest path confirms recovery")
    }

    private static func authWaitDoesNotRetry() throws {
        let s = Scenario()
        s.tick("auth_required", streams: 0)
        s.advance(500)
        s.controller.notePathChange("cellular|pdp_ip0")
        s.tick("auth_required", streams: 0)
        try check(s.controller.phase == .authentication && s.events.isEmpty,
                  "Auth-required state must wait for the user rather than retrying")
    }

    private static func coalescedHandover() throws {
        let s = Scenario()
        s.tick()
        s.controller.notePathChange("wifi|en0")
        s.controller.notePathChange("cellular|pdp_ip0")
        try check(s.events.isEmpty, "Path observations must be coalesced before the next tick")
        s.advance(3)
        s.tick(streams: 5)
        try check(s.events == ["reconnect"], "A burst of physical changes must start one reconnect")
        s.controller.notePathChange("cellular|pdp_ip0")
        s.advance(3)
        s.tick(streams: 5)
        try check(s.events == ["reconnect"], "Path observations must not overlap an active attempt")
    }

    private static func idleDirectPeerDoesNotLoop() throws {
        let s = Scenario()
        s.tick("connecting", streams: 1, total: 1)
        s.advance(1_000)
        s.tick("connecting", streams: 1, total: 1)
        try check(s.events.isEmpty, "A direct tunnel may wait for the first traffic to handshake")
    }

    private static func oldSnapshotDoesNotFakeSuccess() throws {
        let s = Scenario()
        s.tick(rx: 128, wgRX: 10)
        s.controller.requestSoftRecovery("manual")
        s.advance(11)
        s.tick(rx: 128, wgRX: 10)
        try check(s.controller.phase == .recovering && s.events == ["reconnect"],
                  "Cached healthy snapshot must not finish a newly started recovery")
        s.advance(1)
        s.tick(rx: 256, wgRX: 20)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "Fresh WireGuard RX confirms actual recovery")
    }

    private static func sleepTimeIsNotRecoveryTime() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 8
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        s.advance(1)
        s.controller.noteSleep()
        s.advance(3_600)
        s.tick(streams: 0)
        s.controller.noteWake()
        s.tick(streams: 0)
        try check(s.controller.phase == .recovering && s.events == ["reconnect"],
                  "Sleep interval must not exhaust active recovery time")
    }

    private static func boundedEscalation() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 5
        s.controller.policy.backoff = [4]
        s.controller.policy.maxReconnect = 1
        s.controller.policy.maxHard = 1
        s.tick(streams: 4)
        s.controller.requestSoftRecovery("manual")
        try check(s.events == ["reconnect"], "Start with soft recovery for a live but stale session")
        s.advance(6)
        s.tick(streams: 4)
        try check(s.controller.phase == .backingOff && s.events == ["reconnect"],
                  "Recovery must back off before escalating")
        s.advance(3)
        s.tick(streams: 4)
        try check(s.events == ["reconnect"], "Backoff must prohibit early retry")
        s.advance(2)
        s.tick(streams: 4)
        try check(s.events == ["reconnect", "hard"], "Soft-retry exhaustion must escalate to hard recovery")
        s.advance(6)
        s.tick(streams: 4)
        s.advance(5)
        s.tick(streams: 4)
        try check(s.controller.phase == .waitingForPath && s.events == ["reconnect", "hard"],
                  "Network retry exhaustion must not cancel the tunnel")
        s.advance(120)
        s.tick(streams: 4)
        try check(s.events == ["reconnect", "hard"], "No retry without a fresh path or user request")
    }

    private static func successfulHardRecoveryReopensBudget() throws {
        let s = Scenario()
        s.controller.policy.maxReconnect = 0
        s.controller.policy.maxHard = 2
        s.controller.policy.recoveryDeadline = 5
        s.controller.policy.recoverySettle = 2
        s.controller.policy.backoff = [4]
        s.tick()
        s.controller.notePathChange("cellular|pdp_ip0")
        s.tick()
        s.advance(6)
        s.tick(streams: 0)
        s.advance(5)
        s.tick(streams: 0)
        try check(s.events == ["hard", "hard"], "Second hard attempt should spend the old episode budget")
        s.advance(1)
        s.tick("connecting", streams: 0)
        s.advance(2)
        s.tick(rx: 4_096, handshake: 0, wgRX: 4_096)
        try check(s.controller.phase == .healthy, "A new generation restored all streams and traffic")
        s.advance(4)
        s.controller.notePathChange("wifi|en0")
        s.tick(rx: 4_096)
        try check(s.controller.phase == .recovering && s.events == ["hard", "hard", "hard"],
                  "A new settled path after recovery must not inherit the exhausted budget")
    }

    private static func pathFlapsCannotBypassCooldown() throws {
        let s = Scenario()
        s.controller.policy.maxReconnect = 1
        s.controller.policy.maxHard = 0
        s.controller.policy.recoveryDeadline = 5
        s.controller.policy.backoff = [4]
        s.controller.policy.exhaustedCooldown = 20
        s.tick(streams: 0)
        s.controller.notePathChange("cellular")
        s.tick(streams: 0)
        s.advance(6)
        s.tick(streams: 0)
        s.advance(5)
        s.tick(streams: 0)
        try check(s.controller.phase == .waitingForPath, "An unsuccessful episode must reach cooldown")
        for i in 1...4 {
            s.advance(4)
            s.controller.notePathChange("path-\(i)")
            s.tick(streams: 0)
        }
        try check(s.events == ["reconnect"], "Changing paths must not bypass cooldown")
        s.advance(5)
        s.tick("auth_required", streams: 0)
        try check(s.events == ["reconnect"], "A new path must not bypass a pending sign-in")
        s.tick("connected", streams: 2)
        try check(s.events == ["reconnect", "reconnect"], "Only one retry on the newest settled path")
    }

    private static func progressCannotExtendRecoveryIndefinitely() throws {
        let s = Scenario()
        s.controller.policy.recoveryDeadline = 10
        s.controller.policy.recoveryMaxDuration = 20
        s.controller.policy.maxBackoff = 3
        s.controller.policy.backoff = [120]
        s.tick(streams: 2)
        s.controller.requestSoftRecovery("manual")
        for i in 1...4 {
            s.advance(5)
            s.tick(streams: 2, rx: Int64(i * 500))
        }
        try check(s.controller.phase == .backingOff, "Partial RX cannot extend recovery beyond the hard limit")
        s.advance(2)
        s.tick(streams: 2, rx: 2_000)
        try check(s.events == ["reconnect"], "Must still honour backoff")
        s.advance(1)
        s.tick(streams: 2, rx: 2_000)
        try check(s.events == ["reconnect", "reconnect"], "Backoff may not exceed its cap")
    }

    private static func lteRelayReadyButWireGuardSilent() throws {
        let s = Scenario()
        s.controller.policy.pathTrafficDeadline = 12
        s.controller.policy.backoff = [4]
        s.tick(handshake: 57, wgRX: 1000)
        s.controller.notePathChange("cellular|pdp_ip0")
        s.tick(handshake: 57, wgRX: 1000)
        s.advance(2)
        s.tick(streams: 8, total: 12, rx: 1000, handshake: 59, wgRX: 1000, wgTX: 4096)
        for i in 1...3 {
            s.advance(4)
            s.tick(streams: min(12, 8 + i * 2), total: 12, rx: Int64(1000 + i * 500),
                   handshake: Int64(59 + i * 4), wgRX: 1000, wgTX: Int64(4096 + i))
        }
        try check(s.events == ["reconnect"] && s.controller.phase == .backingOff,
                  "Even 12/12 with relay RX must not count as WireGuard recovery")
        s.advance(4)
        s.tick(handshake: 75, wgRX: 1000, wgTX: 4200)
        try check(s.events == ["reconnect", "reconnect"], "Demand deadline should schedule a bounded retry")
    }

    private static func partialPathWithRealReplyIsUsable() throws {
        let s = Scenario()
        s.tick(handshake: 57, wgRX: 100)
        s.controller.notePathChange("cellular")
        s.tick(handshake: 57, wgRX: 100)
        s.advance(4)
        s.tick(streams: 8, total: 12, handshake: 61, wgRX: 200, wgTX: 100)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "Fresh WireGuard RX should confirm a partial relay path without another restart")
    }

    private static func newWifiSupersedesLteProof() throws {
        let s = Scenario()
        s.tick(handshake: 57, wgRX: 100)
        s.controller.notePathChange("cellular")
        s.tick(handshake: 57, wgRX: 100)
        s.advance(4)
        s.controller.notePathChange("wifi")
        s.tick(handshake: 0, wgRX: 400)
        try check(s.controller.phase == .recovering && s.events == ["reconnect", "reconnect"],
                  "A newly settled path must outrank evidence from the previous path")
        s.advance(4)
        s.tick(handshake: 4, wgRX: 400)
        try check(s.controller.phase != .healthy, "Old path handshake must not carry over")
        s.advance(2)
        s.tick(streams: 9, handshake: 0, wgRX: 500)
        try check(s.controller.phase == .healthy && s.events == ["reconnect", "reconnect"],
                  "New path proof must not wait for missing relay streams")
    }

    private static func idleHandoffAndCounterResetDoNotFakeSuccess() throws {
        let s = Scenario()
        s.tick(handshake: 57, wgRX: 10000, wgTX: 10000)
        s.controller.notePathChange("cellular")
        s.tick(handshake: 57, wgRX: 10000, wgTX: 10000)
        s.advance(12)
        s.tick(streams: 8, handshake: -1, wgRX: 100, wgTX: 100, epoch: 1)
        try check(s.controller.phase == .waiting && s.events == ["reconnect"],
                  "Counter resets and no fresh demand must not confirm or restart an idle path")
        s.advance(240)
        s.tick(streams: 8, handshake: -1, wgRX: 100, wgTX: 100, epoch: 1)
        try check(s.events == ["reconnect"], "Idle partial path should not restart in a loop")
    }

    private static func stationaryStallSpendsBoundedBudget() throws {
        let s = Scenario()
        s.controller.policy.backoff = [4]
        s.tick(streams: 12, total: 12, wgRX: 100)
        var sawBackoff = false
        for i in 1...100 {
            s.advance(2)
            let hardCount = s.events.filter { $0 == "hard" }.count
            // The core redials streams and receives TURN control traffic while
            // each individual WG TX delta is smaller than the demand threshold.
            let streams = i.isMultiple(of: 9) ? 8 : 12
            s.tick(streams: streams, total: 12, rx: Int64(i * 500),
                   handshake: Int64(600 + i * 2), wgRX: Int64(100 + hardCount * 500),
                   wgTX: Int64(64 * i), epoch: UInt64(hardCount))
            try check(s.controller.phase != .healthy, "Relay traffic and 12/12 cannot confirm peer recovery")
            try check(!s.controller.shouldReassert(s.lastSnapshot), "A live relay must pass traffic during proof")
            sawBackoff = sawBackoff || s.controller.phase == .backingOff
            if s.controller.phase == .waitingForPath { break }
        }
        try check(sawBackoff && s.events == ["reconnect", "reconnect", "hard", "hard"] &&
                  s.controller.phase == .waitingForPath, "Persistent demand must spend exactly the configured budget")
        try check(s.log.contains { $0.contains("source=stationary") && $0.contains("action=hard") } &&
                  !s.log.contains { $0.contains("confirmed") }, "Stationary diagnostics must identify the failed attempt")
    }

    private static func stationaryPartialPeerReply() throws {
        let s = Scenario()
        s.controller.policy.backoff = [4]
        s.tick(streams: 12, total: 12)
        s.advance(2)
        s.tick(streams: 12, total: 12, tx: 4096, wgRX: 100)
        s.advance(8)
        s.tick(streams: 12, total: 12, tx: 8192, wgRX: 100)
        s.advance(2)
        s.tick(streams: 8, total: 12, tx: 8192, wgRX: 100, wgTX: 512)
        s.advance(12)
        s.tick(streams: 12, total: 12, tx: 8192, wgRX: 100, wgTX: 1024)
        try check(s.controller.phase == .backingOff && s.events == ["reconnect"], "Expected an unproved reconnect")
        for i in 1...30 {
            s.advance(2)
            s.tick(streams: 8, total: 12, tx: Int64(8192 + i * 8192), handshake: Int64(600 + i * 2),
                   wgRX: Int64(100 + i * 60), wgTX: Int64(1024 + i * 500))
            try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                      "A fresh peer response at 8/12 must cancel backoff and keep the relay usable")
        }
        try check(s.log.contains { $0.contains("source=stationary") && $0.contains("confirmed proof=wireguard-rx relay=8/12") },
                  "Diagnostics must identify the reply at partial capacity")
    }

    private static func stationarySampleFreshness() throws {
        let s = Scenario()
        // Device stats unavailable when the command finishes. An old cached
        // sample from before the command must not substitute for the baseline.
        s.controller.sampleWireGuard = { nil }
        s.tick()
        s.advance(2)
        s.tick(tx: 8192, wgRX: 100, epoch: 5)
        s.advance(8)
        s.tick(tx: 9000)
        try check(s.events == ["reconnect"], "Expected stationary attempt")
        s.advance(2)
        s.tick(tx: 9000, wgRX: 400, epoch: 5, sampleOffset: -3)
        s.tick(tx: 9000, wgRX: 450, epoch: 5, sampleOffset: -2)
        s.advance(2)
        s.tick(tx: 9000, wgRX: 600, wgTX: 100, epoch: 5)
        try check(s.controller.phase != .healthy, "Pre-attempt readings or cross-boundary RX cannot certify recovery")
        s.advance(2)
        s.tick(tx: 9000, wgRX: 900, wgTX: 100, epoch: 5, sampleOffset: -2)
        s.tick(tx: 9000, wgRX: 900, wgTX: 100, epoch: 5, sampleOffset: 3)
        s.advance(8)
        s.tick(tx: 9000, wgRX: 900, wgTX: 100, epoch: 5, sampleOffset: -6)
        try check(s.controller.phase != .healthy, "Duplicate, future, or delayed WG samples cannot prove recovery")
        s.advance(2)
        s.tick(tx: 9000, handshake: 6, wgRX: 9999, wgTX: 800, epoch: 6)
        try check(s.controller.phase != .healthy, "An inherited handshake cannot certify a new counter generation")
        s.advance(2)
        s.tick(tx: 9000, wgRX: 15000, wgTX: 1000, epoch: 5)
        s.advance(2)
        s.tick(tx: 9000, wgRX: 15001, wgTX: 200, epoch: 6)
        try check(s.controller.phase != .healthy, "An epoch change, older epoch or partial counter rollback must rebase")
        s.advance(2)
        s.tick(tx: 9000, wgRX: 15002, wgTX: 200, epoch: 6)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"], "Fresh RX within the new epoch confirms")
    }

    private static func sleepAndSparseControlAreIdle() throws {
        let s = Scenario()
        s.tick()
        s.advance(2)
        s.tick(wgRX: 100)
        s.advance(2)
        s.tick(wgRX: 100, wgTX: 64)
        s.controller.noteSleep()
        s.advance(3600) // The extension did not run its timer during sleep.
        s.controller.noteWake(afterLongSleep: true)
        var sent: Int64 = 10_000
        for i in 0...100 {
            s.advance(2)
            if i % 15 == 2 { sent += 148 }
            s.tick(streams: 8, total: 12, tx: sent, txRate: 4096, handshake: 600,
                   wgRX: 10_000, wgTX: sent)
        }
        try check(s.events.isEmpty && s.controller.phase != .healthy,
                  "Sleep counters, a cached rate and isolated 148-byte packets cannot wake, confirm, or restart")

        s.controller.noteSleep()
        s.advance(3600)
        s.controller.noteWake(afterLongSleep: true)
        for i in 0...10 {
            s.advance(2)
            s.tick(tx: sent, handshake: 600, wgRX: 10_000, wgTX: sent + Int64(i * 64))
            if s.events == ["wake"] { break }
        }
        try check(s.events == ["wake"], "A long sleep still allows the existing TURN wake on fresh post-wake demand")
    }

    private static func sleepDuringStationaryBackoff() throws {
        let s = Scenario()
        s.tick()
        s.advance(2)
        s.tick(tx: 4096, wgRX: 100)
        s.advance(8)
        s.tick(tx: 8192, wgRX: 100)
        s.advance(2)
        s.tick(tx: 8192, wgRX: 100, wgTX: 512)
        s.advance(12)
        s.tick(tx: 8192, wgRX: 100, wgTX: 1024)
        try check(s.controller.phase == .backingOff, "Expected backoff before sleep")
        s.controller.noteSleep()
        s.advance(3600)
        s.controller.noteWake(afterLongSleep: true)
        for _ in 1...20 {
            s.advance(2)
            s.tick(tx: 90_000, handshake: 600, wgRX: 90_000, wgTX: 90_000)
        }
        try check(s.events == ["reconnect"] && s.controller.phase != .healthy,
                  "Sleep must preserve the backoff budget without spending it or confirming suspended bytes")
        s.advance(2)
        s.tick(tx: 90_000, wgRX: 90_100, wgTX: 90_000)
        try check(s.events == ["reconnect"] && s.controller.phase == .healthy, "Fresh post-wake WG RX cancels backoff")
    }

    private static func stationaryCooldownReopensForDemand() throws {
        let s = Scenario()
        s.controller.policy.maxReconnect = 1
        s.controller.policy.maxHard = 0
        s.controller.policy.backoff = [4]
        s.controller.policy.exhaustedCooldown = 20
        s.tick()
        var sent: Int64 = 0
        for _ in 1...40 {
            s.advance(2)
            sent += 1024 // No WG stats; fallback relay demand spans several ticks.
            s.tick(tx: sent)
            if s.controller.phase == .waitingForPath { break }
        }
        try check(s.events == ["reconnect"] && s.controller.phase == .waitingForPath,
                  "Cumulative relay fallback must exhaust its single soft retry")
        for _ in 1...30 {
            s.advance(2)
            sent += 1024
            s.tick(tx: sent)
        }
        try check(s.events == ["reconnect"], "Continuous TX must not purchase a new budget each cooldown")
        for i in 1...20 {
            s.advance(2)
            s.tick(rx: Int64(i * 500), tx: sent)
        }
        try check(s.events == ["reconnect"] && s.controller.phase == .waitingForPath,
                  "Cooldown expiry and relay RX alone cannot restart a stationary path")
        for _ in 1...20 {
            s.advance(2)
            sent += 1024
            s.tick(rx: 10_000, tx: sent)
            if s.events.count == 2 { break }
        }
        try check(s.events == ["reconnect", "reconnect"],
                  "Fresh unanswered demand after cooldown must rearm recovery on the same interface")
    }

    private static func queuedRebindNeedsSettledEvidence() throws {
        let s = Scenario()
        s.tick()
        s.advance(2)
        s.tick(tx: 4096, wgRX: 100)
        s.advance(8)
        s.tick(tx: 8192, wgRX: 100)
        try check(s.events == ["reconnect"], "Expected the same-path watchdog to queue a soft rebind")
        s.advance(2)
        s.tick(tx: 8192, handshake: 0, wgRX: 500)
        s.advance(8)
        s.tick(tx: 8192, handshake: 8, wgRX: 500)
        try check(s.controller.phase != .healthy,
                  "A reply observed before an asynchronous rebind settles must not be replayed as recovery")
        s.advance(2)
        s.tick(tx: 8192, handshake: 10, wgRX: 510)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "RX after the settle boundary should confirm the peer even without a visible stream dip")
    }

    private static func unavailablePeerStatsDoNotInventRX() throws {
        let s = Scenario()
        s.tick()
        s.advance(2)
        s.tick(tx: 4096, wgRX: 10_000, wgTX: 10_000)
        s.advance(8)
        s.tick(tx: 8192, wgRX: 10_000, wgTX: 10_000)
        s.advance(10)
        s.tick(tx: 8192, wgRX: 10_000, wgTX: 10_000)
        s.advance(2)
        s.tick(tx: 8192, handshake: -1, wgRX: 0, wgTX: 0)
        s.advance(2)
        s.tick(tx: 8192, wgRX: 10_000, wgTX: 10_000)
        try check(s.controller.phase != .healthy && s.events == ["reconnect"],
                  "An up=true zero/zero stats read failure cannot manufacture peer RX when totals return")
        s.advance(2)
        s.tick(tx: 8192, wgRX: 10_001, wgTX: 10_000)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"], "Subsequent genuine peer RX must count")
    }

    private static func firstPostWakeBurstIsVisible() throws {
        let s = Scenario()
        s.tick(wgRX: 100, wgTX: 100)
        s.controller.noteSleep()
        s.advance(600)
        s.controller.noteWake(afterLongSleep: true)
        s.tick(wgRX: 500, wgTX: 500)
        try check(s.events.isEmpty && s.controller.phase != .healthy, "A new post-wake baseline is not a reply")
        s.advance(2)
        s.tick(wgRX: 500, wgTX: 1000)
        try check(s.events == ["wake"], "The first genuine outbound burst after resume must be observable")
    }

    private static func isolatedHandoffControlIsIdle() throws {
        let s = Scenario()
        s.tick(wgRX: 100)
        s.controller.notePathChange("cellular")
        s.tick(wgRX: 100)
        for i in 1...25 {
            s.advance(2)
            s.tick(streams: 8, total: 12, wgRX: 100, wgTX: i < 2 ? 0 : 148)
        }
        try check(s.controller.phase == .waiting && s.events == ["reconnect"],
                  "One ambiguous control-size TX must not spend further attempts on an idle handoff")
    }

    private static func terminalCoreErrorDoesNotRetry() throws {
        let s = Scenario()
        s.tick()
        s.tick("error", streams: 0)
        try check(s.controller.phase == .failed && s.events == ["giveUp"],
                  "A terminal core error must stop instead of recycling the same invalid session")
        s.advance(500)
        s.controller.requestSoftRecovery("late manual request")
        s.controller.notePathChange("cellular|pdp_ip0")
        s.tick("error", streams: 0)
        try check(s.events == ["giveUp"], "Late events must not restart a terminal core session")
    }

    static func main() throws {
        let cases: [(String, () throws -> Void)] = [
            ("healthy and idle", healthyIdle),
            ("partial stream stall", partialStall),
            ("outbound black hole", outboundBlackhole),
            ("progress extends deadline", progressExtendsDeadline),
            ("stop cancels backoff", stopClearsBackoffAndRestartsFresh),
            ("offline retry suspension", offlineSuspendsRecovery),
            ("physical path restoration", networkReturnStartsOnce),
            ("manual challenge preserved", captchaDoesNotRetry),
            ("auth-required wait", authWaitDoesNotRetry),
            ("coalesced physical handover", coalescedHandover),
            ("idle direct peer", idleDirectPeerDoesNotLoop),
            ("stale snapshot guard", oldSnapshotDoesNotFakeSuccess),
            ("sleep interval exclusion", sleepTimeIsNotRecoveryTime),
            ("bounded escalation", boundedEscalation),
            ("successful handoff resets consecutive failure count", successfulHardRecoveryReopensBudget),
            ("path flaps respect exhaustion cooldown and auth pause", pathFlapsCannotBypassCooldown),
            ("recovery and backoff hard limits", progressCannotExtendRecoveryIndefinitely),
            ("LTE relay readiness is not WireGuard recovery", lteRelayReadyButWireGuardSilent),
            ("partial relay with a WireGuard reply", partialPathWithRealReplyIsUsable),
            ("settled Wi-Fi supersedes LTE recovery", newWifiSupersedesLteProof),
            ("idle handoff and counter epoch reset", idleHandoffAndCounterResetDoNotFakeSuccess),
            ("stationary 12/12 escalates through the bounded hard-restart budget", stationaryStallSpendsBoundedBudget),
            ("stationary 8/12 peer reply cancels backoff", stationaryPartialPeerReply),
            ("stationary sample timestamps, epoch and counter validity", stationarySampleFreshness),
            ("idle sleep, sparse control packets and demand-gated wake", sleepAndSparseControlAreIdle),
            ("stationary backoff across sleep", sleepDuringStationaryBackoff),
            ("stationary cooldown rearms on fresh unanswered demand", stationaryCooldownReopensForDemand),
            ("queued stationary rebind waits for settled peer evidence", queuedRebindNeedsSettledEvidence),
            ("unavailable zero WireGuard stats cannot invent RX", unavailablePeerStatsDoNotInventRX),
            ("first genuine post-wake burst is observed", firstPostWakeBurstIsVisible),
            ("one control-size packet on an idle handoff", isolatedHandoffControlIsIdle),
            ("terminal core error", terminalCoreErrorDoesNotRetry),
        ]
        for (name, test) in cases {
            do {
                try test()
                print("PASS \(name)")
            } catch {
                throw Failure(description: "\(name): \(error)")
            }
        }
        print("PASS \(cases.count) reconnect regressions")
    }
}
