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
            controller.giveUp = { [weak self] _ in self?.events.append("giveUp") }
            controller.start()
        }

        func advance(_ seconds: TimeInterval) {
            clock.time += seconds
        }

        func tick(
            _ state: String = "connected", streams: Int = 6, total: Int = 6,
            rx: Int64 = 0, tx: Int64 = 0, rxRate: Int64 = 0, txRate: Int64 = 0,
            handshake: Int64 = -1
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
        s.tick()
        s.advance(12)
        s.tick(rx: 8_192)
        try check(s.controller.phase == .healthy && s.events == ["reconnect"],
                  "A completed challenge with fresh RX should finish active recovery")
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
        try check(s.controller.phase == .failed && s.events == ["reconnect", "hard", "giveUp"],
                  "Hard-retry budget exhaustion must give up once")
        s.advance(120)
        s.tick(streams: 4)
        try check(s.events == ["reconnect", "hard", "giveUp"], "Terminal failure must not loop")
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
