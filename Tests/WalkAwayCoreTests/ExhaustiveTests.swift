// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

/// Bounded model check of `GuardCore`.
///
/// A small world (one paired key P, one unpaired key U, a screen, a clock) is driven through
/// EVERY sequence of the actions below up to a fixed length, and through long seeded random
/// sequences. After every step five properties are checked:
///
///   S1  A lock is never requested while the paired key is plugged in.
///   S2  A lock is never requested unless the paired key had been armed.
///   L1  If the paired key leaves an armed, unlocked Mac and stays away, the screen ends up
///       locked: within 7 s when awake, or within 7 s of the next wake when asleep.
///   L2  If the paired key is plugged in, readable, and the Mac is awake and unlocked, the
///       guard ends up armed within 100 s, with no further events at all.
///   L3  If the key is plugged in and readable, the Mac is awake and unlocked, and the key is
///       no longer paired to the account, the guard ends up NOT armed within 100 s, with no
///       further events at all. (The menu must not go on saying "Armed" about an un-paired key.)
///
/// "Paired" can change while the key is in: the `togglePairing` action un-pairs and re-pairs P.
/// S1, S2 and L1 are about a key the guard armed, whatever happened to its pairing afterwards.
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
    /// P is paired to the account right now. `sc_auth unpair` while the key is in makes it false.
    var paired = true

    var now: TimeInterval = 0
    var seq = 0
    var timers: [(at: TimeInterval, seq: Int, key: TimerKey)] = []

    // Ghost state used only to state the properties.
    /// When set, every `GuardCore.handle` call is recorded for the Lean differential check.
    var trace: [String]?

    var owed = false          // P left while armed and unlocked, and has not come back
    var everArmed = false
    var violation: String?

    func read(_ id: TokenID) -> Verification {
        if env.screenLocked { return .unreadable } // certificates are unreadable behind the lock
        if id == World.u { return .unmatched }
        if slow { return .unreadable }
        return paired ? .matched : .unmatched
    }

    mutating func send(_ event: Event) {
        let effects = core.handle(event, env: env)
        if trace != nil {
            trace!.append(TraceFormat.line(event: event, env: env, effects: effects, after: core))
        }
        for effect in effects {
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
        case rescan, spuriousInsertReport, toggleSlow, togglePairing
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
        case .togglePairing:
            paired.toggle()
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
        if keyIn, !future.env.screenLocked, !future.slow, future.paired, !future.core.armedTokens.contains(World.p) {
            return "L2: paired key is in, readable and the screen is unlocked, but the guard is still not armed after 100 s (\(future.core.display))"
        }
        if keyIn, !future.env.screenLocked, !future.slow, !future.paired, future.core.armedTokens.contains(World.p) {
            return "L3: the key is in, readable and no longer paired, but the guard still says armed after 100 s"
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

/// One line per `GuardCore.handle` call, in the format `lean/WalkAwayCore.lean` replays.
/// Keys are numbered 1 (paired, "P") and 2 (unpaired, "U").
enum TraceFormat {
    static func number(_ id: TokenID) -> Int { id == World.p ? 1 : 2 }
    static func list(_ values: [String]) -> String { values.isEmpty ? "-" : values.joined(separator: ",") }

    static func line(event: Event, env: Environment, effects: [Effect], after core: GuardCore) -> String {
        var kind = "other", id = 0, gen: UInt64 = 0, res = "-"
        switch event {
        case .start: kind = "start"
        case .tokenInserted(let t): kind = "ins"; id = number(t)
        case .tokenRemoved(let t): kind = "rem"; id = number(t)
        case .verified(let t, let g, let r):
            kind = "ver"; id = number(t); gen = g
            res = r == .matched ? "m" : (r == .unmatched ? "u" : "r")
        case .timer(.verifyRetry(let t, let g)): kind = "tretry"; id = number(t); gen = g
        case .timer(.debounce(let t, let g)): kind = "tdeb"; id = number(t); gen = g
        case .timer(.wakeSettle(let g)): kind = "twake"; gen = g
        case .timer(.lockCheck), .timer(.armedRecheck), .screenLocked, .acknowledgeLockFailure: kind = "other"
        case .screenUnlocked: kind = "unlock"
        case .rescan: kind = "rescan"
        case .willSleep: kind = "sleep"
        case .didWake: kind = "wake"
        }
        let keys = [World.p, World.u]
        let locked = effects.contains { if case .lock = $0 { return true } else { return false } }
        let phases = keys.map { key -> String in
            switch core.phases[key] {
            case nil: return "0"
            case .armed?: return "1"
            case .unarmed(_, _, _, .checking)?: return "2"
            case .unarmed(_, _, _, .awaitingUnlock)?: return "3"
            case .unarmed(_, _, _, .unreadable)?: return "4"
            case .unarmed(_, _, _, .unpaired)?: return "5"
            }
        }
        let pending = keys.map { core.pendingRemoval[$0] == nil ? "0" : "1" }
        return [
            "E", kind, String(id), String(gen), res,
            env.screenLocked ? "1" : "0",
            list(env.presentTokens.sorted().map { String(number($0)) }),
            locked ? "1" : "0", String(core.counter),
            list(phases), list(pending), core.wakeSettling == nil ? "0" : "1",
        ].joined(separator: " ")
    }
}

final class DifferentialTraceTests: XCTestCase {
    /// Records real `GuardCore.handle` calls over seeded random runs. With `WALKAWAY_TRACE_OUT`
    /// set, the trace is written there for `lean --run lean/WalkAwayCore.lean <file>` to replay.
    func testRecordTraceForLeanModel() throws {
        var state: UInt64 = 0xD1FF_2026_1217
        func nextRandom() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let actions = World.Action.allCases
        // Random runs rarely hit the exact orderings the re-check of an armed key turns on, so
        // these scripted runs put each of them in the trace on purpose. Each was checked to
        // matter: with that rule changed in the Swift core, the Lean replay reports a mismatch.
        let scripted: [[World.Action]] = [
            // Not paired, paired again before the second look, then not paired: the first
            // count must have been cleared, so the key is still armed after the last re-scan.
            [.insertP, .togglePairing, .rescan, .togglePairing, .tick6s, .togglePairing, .rescan, .tick500ms, .tick6s],
            // Two looks in a row find it not paired: disarmed. Paired again: armed again.
            [.insertP, .togglePairing, .tick40s, .togglePairing, .tick40s, .pullP, .tick6s],
            // Unreadable between two not-paired answers neither counts nor clears.
            [.insertP, .togglePairing, .rescan, .toggleSlow, .tick6s, .toggleSlow, .tick40s],
            // Pulled between the two answers: the pull still locks.
            [.insertP, .togglePairing, .rescan, .pullP, .tick6s],
            // Re-scans while armed and paired, then a pull.
            [.insertP, .rescan, .rescan, .tick40s, .rescan, .pullP, .tick6s],
            // Not paired while the screen is locked, then unlocked.
            [.insertP, .lockByUser, .togglePairing, .tick40s, .tick40s, .unlockWithEvent, .tick40s],
            // Disarmed, then pulled: no lock.
            [.insertP, .togglePairing, .tick40s, .pullP, .tick6s, .insertP, .tick40s],
        ]
        var lines: [String] = []
        var kinds = Set<String>()
        var disarmedByRecheck = 0
        var runs = 0
        for run in 0..<(2000 + scripted.count) {
            var world = World()
            if run < 2000, run % 50 == 49 { world.core = GuardCore(lockAvailable: false) }
            lines.append("R \(world.core.lockAvailable ? 1 : 0)")
            runs += 1
            world.trace = []
            if run < 2000, run % 3 == 0 { world.env.presentTokens = [World.p] }
            world.send(.start)
            if run < 2000 {
                for _ in 0..<80 {
                    _ = world.apply(actions[Int(nextRandom() % UInt64(actions.count))])
                }
            } else {
                for action in scripted[run - 2000] {
                    XCTAssertTrue(world.apply(action), "scripted run \(run - 2000): \(action) was not possible")
                }
                XCTAssertNil(world.violation)
            }
            var keyOneWasArmed = false
            for line in world.trace ?? [] {
                let fields = line.split(separator: " ")
                kinds.insert(String(fields[1]))
                // Key 1 going from armed straight to "not paired" on an unmatched answer is the
                // re-check disarming it. The trace must contain that, or the Lean replay says
                // nothing about it.
                let keyOne = fields[9].split(separator: ",")[0]
                if keyOneWasArmed, keyOne == "5", fields[1] == "ver", fields[2] == "1", fields[4] == "u" {
                    disarmedByRecheck += 1
                }
                keyOneWasArmed = keyOne == "1"
            }
            lines.append(contentsOf: world.trace ?? [])
        }
        // Two orderings no action can produce, because here (as in the macOS shell) a check is
        // answered at once: answers to a superseded re-check, and answers that arrive after the
        // armed key has gone but before its removal is reported. Sent as raw events.
        do {
            var world = World()
            lines.append("R 1")
            runs += 1
            world.trace = []
            world.send(.start)
            XCTAssertTrue(world.apply(.insertP))
            let generation = try XCTUnwrap(world.core.rechecks[World.p]?.generation)
            for _ in 0..<3 { world.send(.verified(World.p, generation: generation + 1000, .unmatched)) }
            XCTAssertTrue(world.core.armedTokens.contains(World.p))
            world.env.presentTokens.remove(World.p)
            for _ in 0..<3 { world.send(.verified(World.p, generation: generation, .unmatched)) }
            world.send(.timer(.armedRecheck(World.p, generation)))
            XCTAssertTrue(world.core.armedTokens.contains(World.p))
            world.send(.tokenRemoved(World.p))
            world.advance(6)
            XCTAssertTrue(world.env.screenLocked, "the removal report must still lock")
            XCTAssertNil(world.violation)
            lines.append(contentsOf: world.trace ?? [])
        }
        // Every event kind the Lean model knows must actually occur in the trace.
        XCTAssertEqual(kinds, ["start", "ins", "rem", "ver", "tretry", "tdeb", "twake", "unlock", "rescan", "sleep", "wake", "other"])
        XCTAssertGreaterThan(lines.count, 100_000)
        XCTAssertGreaterThan(disarmedByRecheck, 100, "the trace must exercise the re-check disarming an armed key")
        print("Differential trace: the re-check disarmed an armed key \(disarmedByRecheck) times.")
        print("Differential trace: \(lines.count - runs) handle() calls over \(runs) runs (\(scripted.count + 1) scripted).")
        if let path = ProcessInfo.processInfo.environment["WALKAWAY_TRACE_OUT"] {
            try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            print("Differential trace written to \(path)")
        }
    }
}
