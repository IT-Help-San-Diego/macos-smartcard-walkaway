// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

/// Drives `GuardCore` the way the macOS shell does, with a fake clock and a fake system.
final class Sim {
    var core: GuardCore
    var env = Environment(presentTokens: [], screenLocked: false)
    /// What a certificate read returns for each token right now.
    var oracle: [TokenID: Verification] = [:]
    /// Whether a lock request actually locks the screen.
    var lockWorks = true

    private(set) var now: TimeInterval = 0
    private var timers: [(at: TimeInterval, seq: Int, key: TimerKey)] = []
    private var seq = 0

    private(set) var locks: [String] = []
    private(set) var confirmed = 0
    private(set) var failed = 0
    private(set) var displayWakes = 0
    private(set) var verifyCalls = 0

    init(lockAvailable: Bool = true) {
        core = GuardCore(lockAvailable: lockAvailable)
    }

    func send(_ event: Event) {
        for effect in core.handle(event, env: env) {
            switch effect {
            case .verify(let id, let generation):
                verifyCalls += 1
                send(.verified(id, generation: generation, oracle[id] ?? .unreadable))
            case .schedule(let key, let after):
                seq += 1
                timers.append((now + after, seq, key))
            case .lock(let reason):
                locks.append(reason)
                if lockWorks { env.screenLocked = true }
            case .wakeDisplay: displayWakes += 1
            case .lockConfirmed: confirmed += 1
            case .lockFailed: failed += 1
            case .log: break
            }
        }
    }

    func advance(_ seconds: TimeInterval) {
        let end = now + seconds
        while let i = timers.indices
            .filter({ timers[$0].at <= end })
            .min(by: { (timers[$0].at, timers[$0].seq) < (timers[$1].at, timers[$1].seq) }) {
            let t = timers.remove(at: i)
            now = t.at
            send(.timer(t.key))
        }
        now = end
    }

    // Physical actions
    func insert(_ id: TokenID, _ v: Verification) {
        oracle[id] = v
        env.presentTokens.insert(id)
        send(.tokenInserted(id))
    }

    func pull(_ id: TokenID) {
        env.presentTokens.remove(id)
        send(.tokenRemoved(id))
    }

    func unlock() {
        env.screenLocked = false
        send(.screenUnlocked)
    }
}

final class GuardCoreTests: XCTestCase {
    let key = "com.apple.pivtoken:PAIRED"
    let other = "com.apple.pivtoken:OTHER"

    // MARK: The basic promise

    func testPairedKeyArmsAndPullLocksOnceAfterDebounce() {
        let s = Sim()
        s.send(.start)
        XCTAssertEqual(s.core.display, .noKey)
        s.insert(key, .matched)
        XCTAssertEqual(s.core.display, .armed(count: 1))

        s.pull(key)
        XCTAssertEqual(s.core.display, .locking)
        s.advance(0.39)
        XCTAssertTrue(s.locks.isEmpty, "must not lock before the debounce ends")
        s.advance(0.02)
        XCTAssertEqual(s.locks.count, 1)
        s.advance(5)
        XCTAssertEqual(s.locks.count, 1)
        XCTAssertEqual(s.confirmed, 1)
        XCTAssertEqual(s.core.display, .noKey)
    }

    func testKeyPresentAtStartArms() {
        let s = Sim()
        s.oracle[key] = .matched
        s.env.presentTokens = [key]
        s.send(.start)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testUnpairedKeyNeverLocks() {
        let s = Sim()
        s.send(.start)
        s.insert(other, .unmatched)
        XCTAssertEqual(s.core.display, .checking)
        s.advance(200) // pairing polls run out
        XCTAssertEqual(s.core.display, .keyUnpaired)
        s.pull(other)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .noKey)
    }

    func testPullingUnpairedKeyDoesNotLockWhilePairedKeyStays() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.insert(other, .unmatched)
        s.pull(other)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    // MARK: Debounce

    func testHubGlitchWithinDebounceDoesNotLockAndStaysArmed() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(0.2)
        s.insert(key, .matched)
        s.advance(5)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        // ...and a real pull afterwards still locks.
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testRealPullRightAfterGlitchStillLocks() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(0.1)
        s.insert(key, .matched)
        s.advance(0.1)
        s.pull(key) // gone for good, before the first debounce timer fires
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    /// v0.2.0 regression: a leftover verification retry fired inside the 400 ms debounce and
    /// cancelled the pending lock. Here every retry and re-scan lands inside that window.
    func testStaleRetriesAndRescansCannotCancelAPendingLock() {
        let s = Sim()
        s.send(.start)
        // Slow certificate publication starts a retry chain...
        s.insert(key, .unreadable)
        s.advance(0.3)
        XCTAssertEqual(s.core.display, .checking)
        // ...then the certificates appear and a re-scan arms the key while that chain is alive.
        s.oracle[key] = .matched
        s.send(.rescan)
        s.advance(1.0)
        XCTAssertEqual(s.core.display, .armed(count: 1))

        s.pull(key)
        s.send(.rescan)
        s.send(.screenUnlocked)
        s.send(.tokenInserted(key)) // spurious report; the key is not present
        for _ in 0..<40 { s.advance(0.01); s.send(.rescan) }
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1, "nothing but the key's physical return may cancel the lock")
    }

    // MARK: Certificate publication and pairing

    func testSlowCertificatePublicationArmsWithinRetryWindow() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .unreadable)
        s.advance(10)
        XCTAssertEqual(s.core.display, .checking)
        s.oracle[key] = .matched
        s.advance(21)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testUnreadableKeyGivesUpVisiblyAndRecoversOnRescan() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .unreadable)
        s.advance(60)
        XCTAssertEqual(s.core.display, .keyUnreadable)
        s.oracle[key] = .matched
        s.send(.rescan)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testKeyInsertedBeforePairingArmsWhenPairingCompletes() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .unmatched) // provisioning: inserted, user has not clicked Pair yet
        s.advance(45)
        XCTAssertEqual(s.core.display, .checking)
        s.oracle[key] = .matched  // pairing written to the directory
        s.advance(3)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1, "the very first walk-away after pairing must lock")
    }

    // MARK: Locked screen

    func testWalkAwayAndReturnCycleRearmsWhileLocked() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(2)
        XCTAssertEqual(s.locks.count, 1)
        XCTAssertTrue(s.env.screenLocked)

        // Back at the desk: certificates are unreadable while locked.
        s.insert(key, .unreadable)
        XCTAssertEqual(s.core.display, .armed(count: 1), "a key verified this session re-arms while locked")
        XCTAssertEqual(s.displayWakes, 1, "displays wake to the unlock prompt")

        // Changed their mind before unlocking: screen is already locked, no second lock call.
        s.pull(key)
        s.advance(2)
        XCTAssertEqual(s.locks.count, 1)

        s.insert(key, .unreadable)
        s.oracle[key] = .matched
        s.unlock()
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(2)
        XCTAssertEqual(s.locks.count, 2)
    }

    func testUnknownKeyInsertedWhileLockedWaitsForUnlock() {
        let s = Sim()
        s.send(.start)
        s.env.screenLocked = true
        s.insert(key, .unreadable)
        XCTAssertEqual(s.core.display, .awaitingUnlock)
        XCTAssertEqual(s.displayWakes, 1)
        s.oracle[key] = .matched
        s.unlock()
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testUnlockWithoutTheKeyDoesNotRelock() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        // Removal the system never reported (for example during a crash of the token daemon).
        s.env.presentTokens = []
        s.env.screenLocked = true
        s.unlock() // Touch ID, key still in a pocket
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .noKey)
    }

    // MARK: Sleep and wake

    /// v0.2.0 regression: sleep disarmed the guard, so a key pulled during sleep never locked.
    func testKeyPulledDuringSleepLocksAfterWakeWhenRemovalIsReported() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.send(.willSleep)
        XCTAssertEqual(s.core.display, .armed(count: 1), "sleep must not disarm")
        s.pull(key) // delivered around wake
        s.send(.didWake)
        s.advance(6)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testKeyPulledDuringSleepLocksEvenIfRemovalIsNeverReported() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.send(.willSleep)
        s.env.presentTokens = [] // no removal event at all
        s.send(.didWake)
        s.advance(4.9)
        XCTAssertTrue(s.locks.isEmpty)
        s.advance(0.2)
        XCTAssertEqual(s.locks.count, 1)
        XCTAssertEqual(s.core.display, .noKey)
    }

    func testKeyPulledJustBeforeSleepLocksImmediately() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(0.1) // lid closes inside the debounce window
        s.send(.willSleep)
        XCTAssertEqual(s.locks.count, 1)
        s.advance(5)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testSlowUsbReenumerationAfterWakeDoesNotLock() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.send(.willSleep)
        s.send(.didWake)
        s.pull(key)        // dock drops the key on wake...
        s.advance(3)       // ...for far longer than the normal 400 ms debounce
        XCTAssertNotEqual(s.core.display, .locking)
        s.insert(key, .matched)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testKeyStillInAfterWakeStaysArmedAndLocksOnPull() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.send(.willSleep)
        s.send(.didWake)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testWakeWithScreenAlreadyLockedDoesNotCallLock() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.send(.willSleep)
        s.env.presentTokens = []
        s.env.screenLocked = true // macOS required a password on wake
        s.send(.didWake)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty)
        XCTAssertEqual(s.core.display, .noKey)
    }

    // MARK: Lock function

    func testNoLockFunctionMeansNeverArmed() {
        let s = Sim(lockAvailable: false)
        s.send(.start)
        s.insert(key, .matched)
        XCTAssertEqual(s.core.display, .lockUnavailable)
        XCTAssertEqual(s.verifyCalls, 0)
        s.pull(key)
        s.advance(5)
        XCTAssertTrue(s.locks.isEmpty)
    }

    func testLockThatDoesNotTakeEffectIsReportedAndSticksUntilAcknowledged() {
        let s = Sim()
        s.lockWorks = false
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(6.9)
        XCTAssertEqual(s.failed, 0, "not reported before the last check")
        s.advance(1.5)
        XCTAssertEqual(s.locks.count, 1)
        XCTAssertEqual(s.failed, 1)
        XCTAssertEqual(s.core.display, .lockFailed)
        s.insert(key, .matched)
        XCTAssertEqual(s.core.display, .lockFailed, "the failure stays visible even after re-arming")
        s.send(.acknowledgeLockFailure)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testLockThatTakesEffectLateIsNotReportedAsFailed() {
        let s = Sim()
        s.lockWorks = false // the screen does not report locked at the first check...
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(1.5)
        XCTAssertEqual(s.failed, 0)
        s.env.screenLocked = true // ...but does before the second
        s.advance(3)
        XCTAssertEqual(s.failed, 0)
        XCTAssertEqual(s.confirmed, 1)
    }

    func testQuickUnlockBeforeTheLockCheckCountsAsConfirmed() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(0.6) // locked at 0.4 s
        s.unlock()     // Apple Watch unlocks before the 1 s check
        s.advance(5)
        XCTAssertEqual(s.failed, 0)
        XCTAssertEqual(s.confirmed, 1)
    }

    func testLockNotificationConfirmsEvenIfTheLockStateKeyNeverReadsLocked() {
        let s = Sim()
        s.lockWorks = false // the lock-state key never reads locked...
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(0.6)
        s.send(.screenLocked) // ...but the system's lock notification arrives
        s.advance(10)
        XCTAssertEqual(s.failed, 0)
        XCTAssertEqual(s.confirmed, 1)
    }

    func testSuccessfulLockClearsAnEarlierFailure() {
        let s = Sim()
        s.lockWorks = false
        s.send(.start)
        s.insert(key, .matched)
        s.pull(key)
        s.advance(9)
        XCTAssertEqual(s.core.display, .lockFailed)
        s.lockWorks = true
        s.insert(key, .matched)
        s.pull(key)
        s.advance(2)
        XCTAssertEqual(s.confirmed, 1)
        XCTAssertEqual(s.core.display, .noKey)
    }

    // MARK: Two paired keys

    func testTwoPairedKeysLockWhenEitherIsPulled() {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        s.insert(other, .matched)
        XCTAssertEqual(s.core.display, .armed(count: 2))
        s.pull(other)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testStatusCodesAreStable() {
        XCTAssertEqual(DisplayState.armed(count: 1).code, "ARMED")
        XCTAssertEqual(DisplayState.noKey.code, "UNARMED_NO_KEY")
        XCTAssertEqual(DisplayState.lockUnavailable.code, "ERROR_LOCK_UNAVAILABLE")
        XCTAssertTrue(DisplayState.lockFailed.isError)
        XCTAssertTrue(DisplayState.armed(count: 2).isArmed)
    }
}
