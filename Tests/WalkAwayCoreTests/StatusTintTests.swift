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
}
