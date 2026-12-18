// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

/// An armed key is looked at again while it stays in. These tests pin down what that re-check
/// may and may not do. The rule: it can take "Armed" away from a key that is plugged in and is
/// no longer paired, and it can do nothing else to the lock.
final class ArmedRecheckTests: XCTestCase {
    private let key = "com.example.token:PAIRED"
    private let second = "com.example.token:SECOND"

    private func armedSim() -> Sim {
        let s = Sim()
        s.send(.start)
        s.insert(key, .matched)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        return s
    }

    // MARK: The defect this fixes (known weakness 11 as it stood up to 0.3.2)

    func testKeyUnpairedWhileArmedStopsSayingArmed() {
        let s = armedSim()
        s.oracle[key] = .unmatched // `sc_auth unpair` while the key is in
        s.advance(29)
        XCTAssertEqual(s.core.display, .armed(count: 1), "not looked at yet")
        s.advance(1.5)
        XCTAssertEqual(s.core.display, .armed(count: 1), "one answer is not enough to disarm")
        s.advance(2)
        XCTAssertEqual(s.core.display, .keyUnpaired)
        XCTAssertFalse(s.core.display.isArmed)
        XCTAssertEqual(s.core.display.menuWord, "Unarmed")
        XCTAssertTrue(s.locks.isEmpty, "disarming is not a reason to lock")
    }

    func testRescanChecksAnArmedKeyAtOnce() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.send(.rescan)
        XCTAssertEqual(s.core.display, .armed(count: 1), "one answer is not enough to disarm")
        s.advance(2.1)
        XCTAssertEqual(s.core.display, .keyUnpaired)
    }

    func testDisarmedKeyDoesNotLockWhenPulled() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.advance(40)
        XCTAssertEqual(s.core.display, .keyUnpaired)
        s.pull(key)
        s.advance(10)
        XCTAssertTrue(s.locks.isEmpty, "the menu said Unarmed, so pulling must not lock")
        XCTAssertEqual(s.core.display, .noKey)
    }

    func testPairedAgainArmsAgain() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.advance(40)
        XCTAssertEqual(s.core.display, .keyUnpaired)
        s.oracle[key] = .matched
        s.advance(31)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    /// After a disarm the key must not come back as armed on the strength of the earlier match.
    func testDisarmedKeyIsNotRearmedByAnUnreadableAnswer() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.advance(40)
        XCTAssertEqual(s.core.display, .keyUnpaired)
        s.oracle[key] = .unreadable
        s.env.screenLocked = true
        s.advance(200)
        s.unlock()
        s.advance(200)
        XCTAssertFalse(s.core.display.isArmed)
    }

    // MARK: What the re-check must never do

    func testOneWrongAnswerDoesNotDisarm() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.advance(30.5) // exactly one unmatched answer
        s.oracle[key] = .matched
        s.advance(300)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    /// Two wrong answers that are not in a row do not add up.
    func testAMatchBetweenTwoWrongAnswersResetsTheCount() {
        let s = armedSim()
        for _ in 0..<5 {
            s.oracle[key] = .unmatched
            s.send(.rescan) // one unmatched answer; a second look is due in 2 s
            s.oracle[key] = .matched
            s.advance(3)    // that second look matches
            XCTAssertEqual(s.core.display, .armed(count: 1))
        }
    }

    func testUnreadableKeyStaysArmed() {
        let s = armedSim()
        s.oracle[key] = .unreadable
        s.advance(600)
        s.send(.rescan)
        s.advance(600)
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testReCheckBehindTheLockScreenStaysArmed() {
        let s = armedSim()
        s.env.screenLocked = true
        s.oracle[key] = .unreadable // certificates cannot be read behind the lock
        s.advance(600)
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    /// The key is pulled while the guard is half-way to disarming it. The pull must lock.
    func testPullBetweenTheTwoAnswersStillLocks() {
        let s = armedSim()
        s.oracle[key] = .unmatched
        s.advance(30.5) // first unmatched answer; the second is due at 32 s
        XCTAssertEqual(s.core.display, .armed(count: 1))
        s.pull(key)
        s.advance(5)
        XCTAssertEqual(s.locks.count, 1)
    }

    /// Re-check timers and re-scans landing inside the 400 ms debounce cannot cancel the lock.
    func testReChecksCannotCancelAPendingLock() {
        let s = armedSim()
        s.advance(29.9)
        s.pull(key)
        for _ in 0..<30 { s.advance(0.01); s.send(.rescan) } // the 30 s re-check timer fires in here
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    /// An answer that arrives after the key has gone, with the removal not yet reported.
    func testAnswerForAnAbsentKeyChangesNothing() {
        let s = armedSim()
        guard let generation = s.core.rechecks[key]?.generation else { return XCTFail("no re-check for an armed key") }
        s.env.presentTokens.remove(key) // gone, and macOS has not said so yet
        s.send(.verified(key, generation: generation, .unmatched))
        s.send(.verified(key, generation: generation, .unmatched))
        s.send(.verified(key, generation: generation, .unmatched))
        XCTAssertEqual(s.core.armedTokens, [key], "still armed, so the removal report still locks")
        s.send(.tokenRemoved(key))
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    func testStaleAnswerIsIgnored() {
        let s = armedSim()
        guard let generation = s.core.rechecks[key]?.generation else { return XCTFail("no re-check for an armed key") }
        s.send(.rescan) // starts a new re-check; the old generation is now stale
        for _ in 0..<5 { s.send(.verified(key, generation: generation, .unmatched)) }
        XCTAssertEqual(s.core.display, .armed(count: 1))
    }

    func testOnlyTheUnpairedKeyOfTwoIsDisarmed() {
        let s = armedSim()
        s.insert(second, .matched)
        XCTAssertEqual(s.core.display, .armed(count: 2))
        s.oracle[second] = .unmatched
        s.advance(40)
        XCTAssertEqual(s.core.armedTokens, [key])
        s.pull(second)
        s.advance(5)
        XCTAssertTrue(s.locks.isEmpty)
        s.pull(key)
        s.advance(1)
        XCTAssertEqual(s.locks.count, 1)
    }

    // MARK: Bookkeeping

    func testEveryArmedKeyHasExactlyOneReCheck() {
        let s = armedSim()
        XCTAssertEqual(Set(s.core.rechecks.keys), s.core.armedTokens)
        s.insert(second, .matched)
        XCTAssertEqual(Set(s.core.rechecks.keys), s.core.armedTokens)
        s.pull(second)
        XCTAssertEqual(Set(s.core.rechecks.keys), s.core.armedTokens)
        s.oracle[key] = .unmatched
        s.advance(40)
        XCTAssertTrue(s.core.rechecks.isEmpty)
        XCTAssertTrue(s.core.armedTokens.isEmpty)
    }

    /// The re-check must not pile up work: an hour armed, with re-scans, is one look per 30 s
    /// plus one per re-scan.
    func testReChecksDoNotMultiply() {
        let s = armedSim()
        let before = s.verifyCalls
        for _ in 0..<10 { s.send(.rescan) }
        s.advance(3600)
        let looks = s.verifyCalls - before
        XCTAssertGreaterThanOrEqual(looks, 120)
        XCTAssertLessThanOrEqual(looks, 131, "one look per 30 s for an hour, plus ten re-scans")
    }
}
