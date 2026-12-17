// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

/// Bounded model check of `GuardCore`.
///
/// A small world (one paired key P, one unpaired key U, a screen, a clock) is driven through
/// EVERY sequence of the actions below up to a fixed length, and through long seeded random
/// sequences. After every step four properties are checked:
///
///   S1  A lock is never requested while the paired key is plugged in.
///   S2  A lock is never requested unless the paired key had been armed.
///   L1  If the paired key leaves an armed, unlocked Mac and stays away, the screen ends up
///       locked: within 7 s when awake, or within 7 s of the next wake when asleep.
///   L2  If the paired key is plugged in, readable, and the Mac is awake and unlocked, the
///       guard ends up armed within 100 s, with no further events at all.
///
/// What this does and does not establish: it is exhaustive up to the stated depth for this
/// model of the system, not a proof for all sequences, and it says nothing about whether macOS
/// reports what the model assumes it reports.
struct World {
    static let p = "P" // paired key
    static let u = "U" // unpaired key

    var core = GuardCore(lockAvailable: true)
    var env = Environment(presentTokens: [], screenLocked: false)
    var asleep = false
    /// macOS has not published P's certificates yet (slow start-up).
    var slow = false

    var now: TimeInterval = 0
    var seq = 0
    var timers: [(at: TimeInterval, seq: Int, key: TimerKey)] = []

    // Ghost state used only to state the properties.
    var owed = false          // P left while armed and unlocked, and has not come back
    var everArmed = false
    var violation: String?

    func read(_ id: TokenID) -> Verification {
        if env.screenLocked { return .unreadable } // certificates are unreadable behind the lock
        if id == World.u { return .unmatched }
        return slow ? .unreadable : .matched
    }

    mutating func send(_ event: Event) {
        for effect in core.handle(event, env: env) {
            switch effect {
            case .verify(let id, let generation):
                send(.verified(id, generation: generation, read(id)))
            case .schedule(let key, let after):
                seq += 1
                timers.append((now + after, seq, key))
            case .lock:
                if env.presentTokens.contains(World.p) { violation = violation ?? "S1: lock requested while the paired key is in" }
                if !everArmed { violation = violation ?? "S2: lock requested though the paired key was never armed" }
                env.screenLocked = true
                owed = false
            case .wakeDisplay, .lockConfirmed, .lockFailed, .log:
                break
            }
        }
        if core.armedTokens.contains(World.p) { everArmed = true }
    }

    mutating func advance(_ seconds: TimeInterval) {
        let end = now + seconds
        while let i = timers.indices
            .filter({ timers[$0].at <= end })
            .min(by: { (timers[$0].at, timers[$0].seq) < (timers[$1].at, timers[$1].seq) }) {
            let timer = timers.remove(at: i)
            now = timer.at
            send(.timer(timer.key))
        }
        now = end
    }

    private mutating func paireKeyLeaves(reported: Bool) {
        if core.armedTokens.contains(World.p) && !env.screenLocked { owed = true }
        env.presentTokens.remove(World.p)
        if reported { send(.tokenRemoved(World.p)) }
    }

    enum Action: CaseIterable {
        case insertP, pullP, pullPUnreported, insertU, pullU
        case tick100ms, tick500ms, tick6s, tick40s
        case sleep, wake, unlockWithEvent, unlockWithoutEvent, lockByUser
        case rescan, spuriousInsertReport, toggleSlow
    }

    /// Applies an action. Returns false if the action is not possible in the current state.
    mutating func apply(_ action: Action) -> Bool {
        let hasP = env.presentTokens.contains(World.p)
        let hasU = env.presentTokens.contains(World.u)
        switch action {
        case .insertP:
            guard !hasP else { return false }
            env.presentTokens.insert(World.p)
            owed = false
            send(.tokenInserted(World.p))
        case .pullP:
            guard hasP else { return false }
            paireKeyLeaves(reported: true)
        case .pullPUnreported:
            // A removal macOS never reports. Only modelled during sleep: while awake, an
            // unreported removal is undetectable by any event-driven design.
            guard hasP, asleep else { return false }
            paireKeyLeaves(reported: false)
        case .insertU:
            guard !hasU else { return false }
            env.presentTokens.insert(World.u)
            send(.tokenInserted(World.u))
        case .pullU:
            guard hasU else { return false }
            env.presentTokens.remove(World.u)
            send(.tokenRemoved(World.u))
        case .tick100ms: guard !asleep else { return false }; advance(0.1)
        case .tick500ms: guard !asleep else { return false }; advance(0.5)
        case .tick6s: guard !asleep else { return false }; advance(6)
        case .tick40s: guard !asleep else { return false }; advance(40)
        case .sleep:
            guard !asleep else { return false }
            asleep = true
            send(.willSleep)
        case .wake:
            guard asleep else { return false }
            asleep = false
            send(.didWake)
        case .unlockWithEvent:
            guard env.screenLocked, !asleep else { return false }
            env.screenLocked = false
            send(.screenUnlocked)
        case .unlockWithoutEvent:
            // The unlock notification is undocumented; model it going missing.
            guard env.screenLocked, !asleep else { return false }
            env.screenLocked = false
        case .lockByUser:
            guard !env.screenLocked, !asleep else { return false }
            env.screenLocked = true
            owed = false
        case .rescan:
            guard !asleep else { return false }
            send(.rescan)
        case .spuriousInsertReport:
            send(.tokenInserted(World.p))
        case .toggleSlow:
            slow.toggle()
        }
        return true
    }

    /// Checks the properties from this state. Works on a copy; the caller's world is untouched.
    func firstViolation() -> String? {
        if let violation { return violation }
        var future = self
        if future.asleep {
            future.asleep = false
            future.send(.didWake)
        }
        future.advance(7)
        if let v = future.violation { return v }
        if future.owed { return "L1: paired key left an armed, unlocked Mac and the screen is still unlocked 7 s later" }
        future.advance(93)
        if let v = future.violation { return v }
        let keyIn = future.env.presentTokens.contains(World.p)
        if keyIn, !future.env.screenLocked, !future.slow, !future.core.armedTokens.contains(World.p) {
            return "L2: paired key is in, readable and the screen is unlocked, but the guard is still not armed after 100 s (\(future.core.display))"
        }
        return nil
    }
}

final class ExhaustiveTests: XCTestCase {
    static let depth = Int(ProcessInfo.processInfo.environment["WALKAWAY_CHECK_DEPTH"] ?? "") ?? 5

    func testEverySequenceUpToDepth() {
        var explored = 0
        var failure: (String, [World.Action])?

        func explore(_ world: World, _ path: [World.Action]) {
            guard failure == nil else { return }
            explored += 1
            if let violation = world.firstViolation() {
                failure = (violation, path)
                return
            }
            guard path.count < ExhaustiveTests.depth else { return }
            for action in World.Action.allCases {
                var next = world
                if next.apply(action) {
                    explore(next, path + [action])
                }
            }
        }

        // Start both from an empty Mac and from a Mac with the paired key already armed.
        var empty = World()
        empty.send(.start)
        explore(empty, [])

        var armed = World()
        armed.env.presentTokens = [World.p]
        armed.send(.start)
        XCTAssertTrue(armed.core.armedTokens.contains(World.p))
        explore(armed, [])

        if let (violation, path) = failure {
            XCTFail("\(violation)\n  after: \(path.map { "\($0)" }.joined(separator: " -> "))")
        }
        print("Exhaustive check: \(explored) states explored to depth \(ExhaustiveTests.depth), \(World.Action.allCases.count) actions.")
        XCTAssertGreaterThan(explored, 100_000)
    }

    func testLongRandomSequences() {
        // SplitMix64, fixed seed: the same sequences on every machine and every run.
        var state: UInt64 = 0x5EED_2026_1217
        func nextRandom() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let actions = World.Action.allCases
        var steps = 0
        for run in 0..<3_000 {
            var world = World()
            world.send(.start)
            var path: [World.Action] = []
            for _ in 0..<60 {
                let action = actions[Int(nextRandom() % UInt64(actions.count))]
                guard world.apply(action) else { continue }
                path.append(action)
                steps += 1
                if let violation = world.firstViolation() {
                    XCTFail("run \(run): \(violation)\n  after: \(path.map { "\($0)" }.joined(separator: " -> "))")
                    return
                }
            }
        }
        print("Random check: \(steps) steps over 3000 seeded sequences of up to 60 actions.")
    }
}
