// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import Foundation

/// The decision logic of the walk-away guard, with nothing else in it.
///
/// `GuardCore` never touches the system. The shell tells it what happened (`Event`) together
/// with what the system looks like right now (`Environment`), and it answers with what to do
/// (`Effect`). It has no clock: delays are requested as `.schedule` effects and come back as
/// `.timer` events. That makes every decision reproducible in a unit test.
///
/// Rules the tests hold it to:
/// - Only a token verified as paired to this account can ever cause a lock.
/// - Once a paired token is armed, the only things that cancel its lock are (a) the token being
///   physically present again when the debounce ends or (b) the screen already being locked.
///   A stale verification retry can never cancel a pending lock.
/// - Sleep does not disarm. A key pulled just before or during sleep still locks.
/// - If the lock function is unavailable, nothing arms and the state says so.
/// - An armed key is checked again while it stays in (every `slowRecheck`, and on a re-scan).
///   It is disarmed only when two checks in a row read its certificates and find none of them
///   paired to this account. One such answer, an unreadable key, or an absent key never disarms,
///   and a check of an armed key can never cancel or delay a lock.

public typealias TokenID = String

public struct Environment: Equatable, Sendable {
    /// Smart-card tokens the system reports as present right now (Secure Enclave tokens excluded).
    public var presentTokens: Set<TokenID>
    public var screenLocked: Bool

    public init(presentTokens: Set<TokenID>, screenLocked: Bool) {
        self.presentTokens = presentTokens
        self.screenLocked = screenLocked
    }
}

/// Result of comparing a token's certificates with the account's paired identities.
public enum Verification: Equatable, Sendable {
    /// A certificate on the token matches a paired identity of this account.
    case matched
    /// Certificates were readable and none of them is paired to this account.
    case unmatched
    /// No certificate could be read (screen locked, or the system has not published them yet).
    case unreadable
}

public enum TimerKey: Hashable, Sendable {
    case verifyRetry(TokenID, UInt64)
    case debounce(TokenID, UInt64)
    case wakeSettle(UInt64)
    case lockCheck(UInt64, attempt: Int)
    /// Time to look again at a key that is armed and still plugged in.
    case armedRecheck(TokenID, UInt64)
}

public enum Event: Equatable, Sendable {
    case start
    case tokenInserted(TokenID)
    case tokenRemoved(TokenID)
    case verified(TokenID, generation: UInt64, Verification)
    case timer(TimerKey)
    case screenUnlocked
    /// The system reported the screen locked. Used only to confirm a lock this guard asked for.
    case screenLocked
    case willSleep
    case didWake
    case rescan
    case acknowledgeLockFailure
}

public enum Effect: Equatable, Sendable {
    /// Read the token's certificates, compare with the paired identities, reply with `.verified`.
    case verify(TokenID, generation: UInt64)
    case schedule(TimerKey, after: TimeInterval)
    case lock(reason: String)
    case wakeDisplay
    case lockConfirmed
    case lockFailed
    case log(String)
}

/// What the menu bar and `--status` show. Ordered by what the user most needs to know.
/// What the menu-bar icon's colour says. See `DisplayState.tint`.
public enum StatusTint: Equatable, Sendable {
    /// Armed: pulling the key locks the Mac. Shown green.
    case protecting
    /// A key is in but the guard is not armed, or a lock is under way. Shown amber.
    case attention
    /// The lock itself cannot be relied on. Shown red.
    case broken
    /// No paired key is plugged in. Not armed, and nothing is wrong. No colour.
    case resting
}

public enum DisplayState: Equatable, Sendable {
    case lockUnavailable
    case lockFailed
    case locking
    case armed(count: Int)
    case checking
    case awaitingUnlock
    case keyUnreadable
    case keyUnpaired
    case noKey

    /// The colour group for the menu-bar icon. Colour is an extra cue on top of the icon's
    /// shape and the word beside it, never the only one: many people cannot tell red from
    /// green. The rule that matters is in the tests: green means armed and nothing else.
    public var tint: StatusTint {
        switch self {
        case .armed: return .protecting
        case .lockUnavailable, .lockFailed: return .broken
        case .noKey: return .resting
        case .locking, .checking, .awaitingUnlock, .keyUnreadable, .keyUnpaired: return .attention
        }
    }

    /// The word shown beside the menu-bar icon. Every state has one, so the icon never has to
    /// be recognised by shape or colour alone, and "Armed" is shown when armed and at no other
    /// time (see the tests).
    public var menuWord: String {
        switch self {
        case .armed: return "Armed"
        case .locking: return "Locking"
        case .checking: return "Checking"
        case .awaitingUnlock, .keyUnreadable, .keyUnpaired: return "Unarmed"
        case .noKey: return "No key"
        case .lockUnavailable: return "Lock off"
        case .lockFailed: return "Check lock"
        }
    }

    /// Stable machine-readable name used by `--status` and the state file.
    public var code: String {
        switch self {
        case .lockUnavailable: return "ERROR_LOCK_UNAVAILABLE"
        case .lockFailed: return "ERROR_LOCK_NOT_CONFIRMED"
        case .locking: return "LOCKING"
        case .armed: return "ARMED"
        case .checking: return "UNARMED_CHECKING_KEY"
        case .awaitingUnlock: return "UNARMED_AWAITING_UNLOCK"
        case .keyUnreadable: return "UNARMED_KEY_UNREADABLE"
        case .keyUnpaired: return "UNARMED_KEY_NOT_PAIRED"
        case .noKey: return "UNARMED_NO_KEY"
        }
    }

    public var isArmed: Bool {
        if case .armed = self { return true }
        return false
    }

    public var isError: Bool {
        self == .lockUnavailable || self == .lockFailed
    }
}

public struct GuardConfig: Equatable, Sendable {
    /// How long a removal must last before it counts. Filters USB hub and dock re-enumeration.
    public var debounce: TimeInterval = 0.40
    /// After wake, removals are judged once, this long after the wake, so that slow USB
    /// re-enumeration does not lock a Mac whose key never left.
    public var wakeSettle: TimeInterval = 5.0
    /// Waits before each check that a requested lock really happened. The lock counts as failed
    /// only if the screen is still unlocked at the last check and no unlock was seen in between.
    public var lockCheckDelays: [TimeInterval] = [1.0, 2.0, 4.0]
    /// Waits between certificate reads while the system is still publishing them (sum 30.75 s).
    public var retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 8, 15]
    /// Interval between pairing checks for a readable token that is not paired yet.
    public var pairingPollInterval: TimeInterval = 2.0
    /// Pairing checks after an insertion (60 x 2 s covers a pairing dialog in progress).
    public var pairingPollsOnInsert: Int = 60
    /// Pairing checks after an unlock, wake reconciliation or manual re-scan.
    public var pairingPollsOnRescan: Int = 15
    /// Once the quick retries are used up, a key that is plugged in but not armed is looked at
    /// again this often for as long as it stays in. This is the only recurring timer, and it
    /// exists so that a missed notification or a late pairing cannot leave the guard unarmed.
    public var slowRecheck: TimeInterval = 30.0
    /// An armed key that stays in is checked again every `slowRecheck`. It is disarmed only
    /// after this many checks in a row find it readable and not paired, so that one wrong
    /// answer from the system cannot switch the lock off. The repeat check comes after
    /// `pairingPollInterval`.
    public var unpairConfirmations: Int = 2

    public init() {}
}

public struct GuardCore: Sendable {
    /// Why a plugged-in key is not armed (yet).
    enum Standing: Equatable, Sendable {
        case checking, awaitingUnlock, unreadable, unpaired
    }

    enum Phase: Equatable, Sendable {
        case armed
        /// Every unarmed key has exactly one live check, identified by `generation`.
        case unarmed(generation: UInt64, attempt: Int, pollsLeft: Int, standing: Standing)
    }

    public let config: GuardConfig
    public let lockAvailable: Bool

    /// The live re-check of an armed key: its generation, and how many checks in a row have
    /// found the key readable and not paired.
    struct Recheck: Equatable, Sendable {
        var generation: UInt64
        var strikes: Int
    }

    private(set) var phases: [TokenID: Phase] = [:]
    /// One entry per armed key, and none for any other key.
    private(set) var rechecks: [TokenID: Recheck] = [:]
    private(set) var knownPaired: Set<TokenID> = []
    private(set) var pendingRemoval: [TokenID: UInt64] = [:]
    private(set) var wakeSettling: UInt64?
    private var lockCheck: UInt64?
    private var lockFailureUnacknowledged = false
    private(set) var counter: UInt64 = 0

    public init(lockAvailable: Bool, config: GuardConfig = GuardConfig()) {
        self.lockAvailable = lockAvailable
        self.config = config
    }

    // MARK: - Read-only state

    public var armedTokens: Set<TokenID> {
        Set(phases.filter { $0.value == .armed }.keys)
    }

    public var hasPendingRemoval: Bool { !pendingRemoval.isEmpty }

    public var display: DisplayState {
        if !lockAvailable { return .lockUnavailable }
        if lockFailureUnacknowledged { return .lockFailed }
        // Just after wake a reported removal is usually USB settling, so do not claim "locking" yet.
        if !pendingRemoval.isEmpty { return wakeSettling == nil ? .locking : .checking }
        let armed = armedTokens.count
        if armed > 0 { return .armed(count: armed) }
        var checking = false, awaiting = false, unreadable = false, unpaired = false
        for phase in phases.values {
            guard case .unarmed(_, _, _, let standing) = phase else { continue }
            switch standing {
            case .checking: checking = true
            case .awaitingUnlock: awaiting = true
            case .unreadable: unreadable = true
            case .unpaired: unpaired = true
            }
        }
        if checking { return .checking }
        if awaiting { return .awaitingUnlock }
        if unreadable { return .keyUnreadable }
        if unpaired { return .keyUnpaired }
        return .noKey
    }

    // MARK: - Events

    public mutating func handle(_ event: Event, env: Environment) -> [Effect] {
        guard lockAvailable else {
            // Never arm without a way to lock. Only keep the failure flag manageable.
            if event == .start {
                return [.log("Lock function unavailable on this macOS build; the guard will not arm.")]
            }
            return []
        }

        var out: [Effect] = []
        switch event {
        case .start:
            for id in env.presentTokens.sorted() {
                beginVerify(id, polls: config.pairingPollsOnInsert, &out)
            }

        case .tokenInserted(let id):
            guard env.presentTokens.contains(id) else { break }
            if needsFreshCheck(id) {
                beginVerify(id, polls: config.pairingPollsOnInsert, &out)
            }

        case .tokenRemoved(let id):
            let wasArmed = phases[id] == .armed
            phases[id] = nil
            rechecks[id] = nil
            guard wasArmed else { break }
            let gen = next()
            pendingRemoval[id] = gen
            if wakeSettling != nil {
                out.append(.log("Paired key \(id) reported removed just after wake; judging once USB has settled."))
            } else {
                out.append(.log("Paired key \(id) removed; confirming after \(Int(config.debounce * 1000)) ms."))
                out.append(.schedule(.debounce(id, gen), after: config.debounce))
            }

        case .verified(let id, let generation, let result):
            if phases[id] == .armed {
                answerArmedRecheck(id, generation, result, env, &out)
                break
            }
            guard case .unarmed(let gen, let attempt, let polls, let standing)? = phases[id], gen == generation else {
                break // answer to a check that has been superseded
            }
            guard env.presentTokens.contains(id) else {
                phases[id] = nil
                break
            }
            var newStanding = standing
            var newAttempt = attempt
            var newPolls = polls
            let delay: TimeInterval
            switch result {
            case .matched:
                knownPaired.insert(id)
                arm(id, generation: gen, why: "certificate matches a paired identity", env, &out)
                return out
            case .unreadable where knownPaired.contains(id):
                arm(id, generation: gen, why: "verified earlier in this session", env, &out)
                return out
            case .unreadable where env.screenLocked:
                newStanding = .awaitingUnlock
                delay = config.slowRecheck
                if standing != .awaitingUnlock {
                    out.append(.log("Key \(id) inserted while the screen is locked; it will be checked after unlock."))
                    if standing == .checking && attempt == 0 {
                        out.append(.wakeDisplay)
                    }
                }
            case .unreadable:
                if attempt < config.retryDelays.count {
                    newStanding = .checking
                    delay = config.retryDelays[attempt]
                    newAttempt = attempt + 1
                } else {
                    newStanding = .unreadable
                    delay = config.slowRecheck
                    if standing != .unreadable {
                        out.append(.log("Key \(id): no certificate became readable after \(config.retryDelays.count) quick retries. NOT armed; checking again every \(Int(config.slowRecheck)) s."))
                    }
                }
            case .unmatched:
                knownPaired.remove(id)
                if polls > 0 {
                    newStanding = .checking
                    delay = config.pairingPollInterval
                    newPolls = polls - 1
                } else {
                    newStanding = .unpaired
                    delay = config.slowRecheck
                    if standing != .unpaired {
                        out.append(.log("Key \(id) is not paired to this account. NOT armed; checking again every \(Int(config.slowRecheck)) s."))
                    }
                }
            }
            phases[id] = .unarmed(generation: gen, attempt: newAttempt, pollsLeft: newPolls, standing: newStanding)
            out.append(.schedule(.verifyRetry(id, gen), after: delay))

        case .timer(.verifyRetry(let id, let generation)):
            guard case .unarmed(let gen, _, _, _)? = phases[id], gen == generation else { break }
            guard env.presentTokens.contains(id) else {
                phases[id] = nil
                break
            }
            out.append(.verify(id, generation: gen))

        case .timer(.armedRecheck(let id, let generation)):
            guard phases[id] == .armed, rechecks[id]?.generation == generation else { break }
            if env.presentTokens.contains(id) {
                out.append(.verify(id, generation: generation))
            } else {
                // Absent with no removal reported. That is for the removal and wake paths to
                // judge, never this one. Keep looking so the key is not forgotten.
                out.append(.schedule(.armedRecheck(id, generation), after: config.slowRecheck))
            }

        case .timer(.debounce(let id, let generation)):
            guard pendingRemoval[id] == generation else { break }
            pendingRemoval[id] = nil
            if env.presentTokens.contains(id) {
                out.append(.log("Key \(id) is back within the debounce window; treating as a USB glitch."))
                if needsFreshCheck(id) {
                    beginVerify(id, polls: config.pairingPollsOnRescan, &out)
                }
            } else {
                requestLock("paired key \(id) removed", env, &out)
            }

        case .timer(.wakeSettle(let generation)):
            guard wakeSettling == generation else { break }
            wakeSettling = nil
            var missing: [TokenID] = []
            for id in pendingRemoval.keys.sorted() {
                pendingRemoval[id] = nil
                if env.presentTokens.contains(id) {
                    if needsFreshCheck(id) {
                        beginVerify(id, polls: config.pairingPollsOnRescan, &out)
                    }
                } else {
                    missing.append(id)
                }
            }
            // A removal the system never reported: armed before sleep, absent now.
            for id in armedTokens.sorted() where !env.presentTokens.contains(id) {
                phases[id] = nil
                rechecks[id] = nil
                missing.append(id)
            }
            if !missing.isEmpty {
                requestLock("paired key \(missing.joined(separator: ", ")) absent after wake", env, &out)
            }
            reverifyUnarmed(env, &out)

        case .timer(.lockCheck(let generation, let attempt)):
            guard lockCheck == generation else { break }
            if env.screenLocked {
                confirmLock(&out)
            } else if attempt + 1 < config.lockCheckDelays.count {
                out.append(.schedule(.lockCheck(generation, attempt: attempt + 1), after: config.lockCheckDelays[attempt + 1]))
            } else {
                lockCheck = nil
                lockFailureUnacknowledged = true
                out.append(.lockFailed)
            }

        case .screenUnlocked:
            // An unlock can only follow a lock, so it settles a lock check that is still open.
            if lockCheck != nil {
                confirmLock(&out)
            }
            // The user just authenticated. An armed key that is absent now is a missed removal
            // report, not a reason to lock the person who is sitting there.
            for id in armedTokens.sorted() where !env.presentTokens.contains(id) && pendingRemoval[id] == nil {
                phases[id] = nil
                rechecks[id] = nil
                out.append(.log("Key \(id) was armed but is absent after unlock; disarmed."))
            }
            reverifyUnarmed(env, &out)

        case .screenLocked:
            if lockCheck != nil {
                confirmLock(&out)
            }

        case .rescan:
            reverifyUnarmed(env, &out)
            // A re-scan also looks again at every armed key that is in, at once.
            for id in env.presentTokens.sorted() where phases[id] == .armed {
                let gen = next()
                rechecks[id] = Recheck(generation: gen, strikes: rechecks[id]?.strikes ?? 0)
                out.append(.verify(id, generation: gen))
            }

        case .willSleep:
            wakeSettling = nil
            // A key pulled moments before sleep: there is no time left to debounce.
            let gone = pendingRemoval.keys.filter { !env.presentTokens.contains($0) }.sorted()
            pendingRemoval.removeAll()
            if !gone.isEmpty {
                requestLock("paired key \(gone.joined(separator: ", ")) removed just before sleep", env, &out)
            }
            for id in env.presentTokens.sorted() where needsFreshCheck(id) && phases[id] == nil {
                beginVerify(id, polls: config.pairingPollsOnRescan, &out)
            }
            // Armed keys stay armed across sleep on purpose.

        case .didWake:
            let gen = next()
            wakeSettling = gen
            out.append(.schedule(.wakeSettle(gen), after: config.wakeSettle))

        case .acknowledgeLockFailure:
            lockFailureUnacknowledged = false
        }
        return out
    }

    // MARK: - Helpers

    private mutating func next() -> UInt64 {
        counter &+= 1
        return counter
    }

    private mutating func beginVerify(_ id: TokenID, polls: Int, _ out: inout [Effect]) {
        let gen = next()
        phases[id] = .unarmed(generation: gen, attempt: 0, pollsLeft: polls, standing: .checking)
        out.append(.verify(id, generation: gen))
    }

    private mutating func reverifyUnarmed(_ env: Environment, _ out: inout [Effect]) {
        for id in phases.keys.sorted() where !env.presentTokens.contains(id) && phases[id] != .armed {
            phases[id] = nil
        }
        for id in env.presentTokens.sorted() where needsFreshCheck(id) {
            beginVerify(id, polls: config.pairingPollsOnRescan, &out)
        }
    }

    /// True unless the key is armed or already in its quick-check phase.
    private func needsFreshCheck(_ id: TokenID) -> Bool {
        switch phases[id] {
        case .armed?: return false
        case .unarmed(_, _, _, .checking)?: return false
        default: return true
        }
    }

    private mutating func arm(_ id: TokenID, generation: UInt64, why: String, _ env: Environment, _ out: inout [Effect]) {
        phases[id] = .armed
        rechecks[id] = Recheck(generation: generation, strikes: 0)
        out.append(.log("ARMED for paired key \(id) (\(why))."))
        if env.screenLocked {
            out.append(.wakeDisplay)
        }
        out.append(.schedule(.armedRecheck(id, generation), after: config.slowRecheck))
    }

    /// The answer to a re-check of an armed key. This never emits a lock and never touches a
    /// pending removal. It can do one thing to the lock logic: disarm a key that is plugged in,
    /// after `unpairConfirmations` readable-and-not-paired answers in a row.
    private mutating func answerArmedRecheck(_ id: TokenID, _ generation: UInt64, _ result: Verification,
                                             _ env: Environment, _ out: inout [Effect]) {
        guard var recheck = rechecks[id], recheck.generation == generation else {
            return // answer to a re-check that has been superseded
        }
        guard env.presentTokens.contains(id) else {
            out.append(.schedule(.armedRecheck(id, generation), after: config.slowRecheck))
            return
        }
        var delay = config.slowRecheck
        switch result {
        case .matched:
            recheck.strikes = 0
        case .unreadable:
            break // says nothing either way (the lock screen, for one); stay armed
        case .unmatched:
            recheck.strikes += 1
            if recheck.strikes >= config.unpairConfirmations {
                rechecks[id] = nil
                knownPaired.remove(id)
                phases[id] = .unarmed(generation: generation, attempt: 0, pollsLeft: 0, standing: .unpaired)
                out.append(.log("Key \(id) is plugged in but is no longer paired to this account. DISARMED: pulling it will NOT lock. Checking again every \(Int(config.slowRecheck)) s."))
                out.append(.schedule(.verifyRetry(id, generation), after: config.slowRecheck))
                return
            }
            delay = config.pairingPollInterval
            out.append(.log("Armed key \(id) was read and did not match a paired identity. Still armed; checking once more before disarming."))
        }
        rechecks[id] = recheck
        out.append(.schedule(.armedRecheck(id, generation), after: delay))
    }

    private mutating func requestLock(_ reason: String, _ env: Environment, _ out: inout [Effect]) {
        if env.screenLocked {
            out.append(.log("Lock wanted (\(reason)) but the screen is already locked."))
            return
        }
        out.append(.lock(reason: reason))
        let gen = next()
        lockCheck = gen
        if let first = config.lockCheckDelays.first {
            out.append(.schedule(.lockCheck(gen, attempt: 0), after: first))
        }
    }

    private mutating func confirmLock(_ out: inout [Effect]) {
        lockCheck = nil
        lockFailureUnacknowledged = false
        out.append(.lockConfirmed)
    }
}
