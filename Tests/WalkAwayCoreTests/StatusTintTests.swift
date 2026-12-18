// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

final class StatusTintTests: XCTestCase {
    private let everyState: [DisplayState] = [
        .lockUnavailable, .lockFailed, .locking, .armed(count: 1), .armed(count: 2),
        .checking, .awaitingUnlock, .keyUnreadable, .keyUnpaired, .noKey,
    ]

    /// The one rule a glance depends on: green is shown when armed and at no other time.
    func testGreenMeansArmedAndNothingElse() {
        for state in everyState {
            XCTAssertEqual(state.tint == .protecting, state.code == "ARMED", "\(state.code)")
        }
    }

    /// A lock that cannot be relied on is red, and nothing else is.
    func testRedMeansTheLockCannotBeReliedOn() {
        for state in everyState {
            XCTAssertEqual(state.tint == .broken, state.code.hasPrefix("ERROR"), "\(state.code)")
        }
    }

    /// A key that is plugged in but not armed never looks like the quiet "no key" state.
    func testAKeyThatIsInButNotArmedAsksForAttention() {
        for state in [DisplayState.checking, .awaitingUnlock, .keyUnreadable, .keyUnpaired, .locking] {
            XCTAssertEqual(state.tint, .attention, "\(state.code)")
        }
        XCTAssertEqual(DisplayState.noKey.tint, .resting)
    }

    /// Every state shows a word, and only the armed state shows "Armed".
    func testEveryStateHasAWordAndOnlyArmedSaysArmed() {
        for state in everyState {
            XCTAssertFalse(state.menuWord.isEmpty, "\(state.code)")
            XCTAssertEqual(state.menuWord == "Armed", state.code == "ARMED", "\(state.code)")
        }
    }

    /// A word that reads as "safe" never sits beside a colour that is not green.
    func testNoUnarmedStateBorrowsTheArmedWordOrColour() {
        for state in everyState where state.code != "ARMED" {
            XCTAssertNotEqual(state.tint, .protecting, "\(state.code)")
            XCTAssertFalse(state.menuWord.lowercased().hasPrefix("armed"), "\(state.code)")
        }
    }
}
