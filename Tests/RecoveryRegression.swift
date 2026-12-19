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

        init() {
            let time = clock
            controller = RecoveryController(now: { time.time }, jitter: { 1 })
            controller.reconnect = { [weak self] _ in self?.events.append("reconnect") }
            controller.hardRecovery = { [weak self] _ in self?.events.append("hard") }
            controller.coreFailed = { [weak self] _ in self?.events.append("giveUp") }
            controller.start()
        }

        func advance(_ seconds: TimeInterval) {
            clock.time += seconds
        }

        func tick(
            _ state: String = "connected", streams: Int = 6, total: Int = 6,
            rx: Int64 = 0, tx: Int64 = 0, rxRate: Int64 = 0, txRate: Int64 = 0,
            handshake: Int64 = -1, wgRX: Int64? = nil, wgTX: Int64 = 0, epoch: UInt64 = 0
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
                sample.tunnel = .init(epoch: epoch, sampledAt: clock.time, rxBytes: wgRX,
                                      txBytes: wgTX, handshakeAge: handshake)
            }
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
        try check(s.controller.phase == .healthy && s.events.isEmpty,
                  "Idle healthy tunnel must not reconnect just because a handshake is old")
    }

    private static func partialStall() throws {
        let s = Scenario()
        s.tick()
        s.advance(1)
        s.tick(streams: 5)
        s.advance(19)
        s.tick(streams: 5)
        try check(s.events.isEmpty, "A transient missing stream must get the partial grace period")
        s.advance(1)
        s.tick(rx: 8_192)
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
        s.tick(rx: 128)
        s.controller.requestSoftRecovery("manual")
        s.advance(11)
        s.tick(rx: 128)
        try check(s.controller.phase == .recovering && s.events == ["reconnect"],
                  "Cached healthy snapshot must not finish a newly started recovery")
        s.advance(1)
        s.tick(rx: 256)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "Fresh RX confirms actual recovery")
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
        s.tick(streams: 8, rx: 1000, handshake: 59, wgRX: 1000, wgTX: 4096)
        for i in 1...3 {
            s.advance(4)
            s.tick(streams: min(12, 8 + i * 2), rx: Int64(1000 + i * 500),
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
        s.tick(streams: 8, handshake: 61, wgRX: 200, wgTX: 100)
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
