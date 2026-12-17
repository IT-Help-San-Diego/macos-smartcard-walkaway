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
}

public enum Event: Equatable, Sendable {
    case start
    case tokenInserted(TokenID)
    case tokenRemoved(TokenID)
    case verified(TokenID, generation: UInt64, Verification)
    case timer(TimerKey)
    case screenUnlocked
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
    public var lockCheckDelays: [TimeInterval] = [1.0, 2.0]
    /// Waits between certificate reads while the system is still publishing them (sum 30.75 s).
    public var retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 8, 15]
    /// Interval between pairing checks for a readable token that is not paired yet.
    public var pairingPollInterval: TimeInterval = 2.0
    /// Pairing checks after an insertion (60 x 2 s covers a pairing dialog in progress).
    public var pairingPollsOnInsert: Int = 60
    /// Pairing checks after an unlock, wake reconciliation or manual re-scan.
    public var pairingPollsOnRescan: Int = 15

    public init() {}
}

public struct GuardCore: Sendable {
    enum Phase: Equatable, Sendable {
        case checking(generation: UInt64, attempt: Int, pollsLeft: Int)
        case awaitingUnlock
        case armed
        case unpaired
        case unreadable
    }

    public let config: GuardConfig
    public let lockAvailable: Bool

    private var phases: [TokenID: Phase] = [:]
    private var knownPaired: Set<TokenID> = []
    private var pendingRemoval: [TokenID: UInt64] = [:]
    private var wakeSettling: UInt64?
    private var lockCheck: UInt64?
    private var lockFailureUnacknowledged = false
    private var counter: UInt64 = 0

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
            switch phase {
            case .checking: checking = true
            case .awaitingUnlock: awaiting = true
            case .unreadable: unreadable = true
            case .unpaired: unpaired = true
            case .armed: break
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
            switch phases[id] {
            case .armed, .checking:
                break // already handled or a check is in flight
            default:
                beginVerify(id, polls: config.pairingPollsOnInsert, &out)
            }

        case .tokenRemoved(let id):
            let wasArmed = phases[id] == .armed
            phases[id] = nil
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
            guard case .checking(let gen, let attempt, let polls)? = phases[id], gen == generation else {
                break // answer to a check that has been superseded
            }
            guard env.presentTokens.contains(id) else {
                phases[id] = nil
                break
            }
            switch result {
            case .matched:
                knownPaired.insert(id)
                arm(id, why: "certificate matches a paired identity", env, &out)
            case .unreadable:
                if knownPaired.contains(id) {
                    arm(id, why: "verified earlier in this session", env, &out)
                } else if env.screenLocked {
                    phases[id] = .awaitingUnlock
                    out.append(.log("Key \(id) inserted while the screen is locked; it will be checked after unlock."))
                    out.append(.wakeDisplay)
                } else if attempt < config.retryDelays.count {
                    phases[id] = .checking(generation: gen, attempt: attempt + 1, pollsLeft: polls)
                    out.append(.schedule(.verifyRetry(id, gen), after: config.retryDelays[attempt]))
                } else {
                    phases[id] = .unreadable
                    out.append(.log("Key \(id): no certificate became readable after \(config.retryDelays.count) retries. NOT armed."))
                }
            case .unmatched:
                knownPaired.remove(id)
                if polls > 0 {
                    phases[id] = .checking(generation: gen, attempt: attempt, pollsLeft: polls - 1)
                    out.append(.schedule(.verifyRetry(id, gen), after: config.pairingPollInterval))
                } else {
                    phases[id] = .unpaired
                    out.append(.log("Key \(id) is not paired to this account. NOT armed."))
                }
            }

        case .timer(.verifyRetry(let id, let generation)):
            guard case .checking(let gen, _, _)? = phases[id], gen == generation else { break }
            guard env.presentTokens.contains(id) else {
                phases[id] = nil
                break
            }
            out.append(.verify(id, generation: gen))

        case .timer(.debounce(let id, let generation)):
            guard pendingRemoval[id] == generation else { break }
            pendingRemoval[id] = nil
            if env.presentTokens.contains(id) {
                out.append(.log("Key \(id) is back within the debounce window; treating as a USB glitch."))
                if phases[id] == nil {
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
                    if phases[id] == nil {
                        beginVerify(id, polls: config.pairingPollsOnRescan, &out)
                    }
                } else {
                    missing.append(id)
                }
            }
            // A removal the system never reported: armed before sleep, absent now.
            for id in armedTokens.sorted() where !env.presentTokens.contains(id) {
                phases[id] = nil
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
                out.append(.log("Key \(id) was armed but is absent after unlock; disarmed."))
            }
            reverifyUnarmed(env, &out)

        case .rescan:
            reverifyUnarmed(env, &out)

        case .willSleep:
            wakeSettling = nil
            if !pendingRemoval.isEmpty {
                // The key was pulled moments before sleep. There is no time left to debounce.
                let ids = pendingRemoval.keys.sorted()
                pendingRemoval.removeAll()
                requestLock("paired key \(ids.joined(separator: ", ")) removed just before sleep", env, &out)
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
        phases[id] = .checking(generation: gen, attempt: 0, pollsLeft: polls)
        out.append(.verify(id, generation: gen))
    }

    private mutating func reverifyUnarmed(_ env: Environment, _ out: inout [Effect]) {
        for id in phases.keys.sorted() where !env.presentTokens.contains(id) && phases[id] != .armed {
            phases[id] = nil
        }
        for id in env.presentTokens.sorted() {
            switch phases[id] {
            case .armed, .checking:
                continue
            default:
                beginVerify(id, polls: config.pairingPollsOnRescan, &out)
            }
        }
    }

    private mutating func arm(_ id: TokenID, why: String, _ env: Environment, _ out: inout [Effect]) {
        phases[id] = .armed
        out.append(.log("ARMED for paired key \(id) (\(why))."))
        if env.screenLocked {
            out.append(.wakeDisplay)
        }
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
