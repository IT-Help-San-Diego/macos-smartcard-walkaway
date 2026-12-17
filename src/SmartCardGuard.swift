// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import CoreGraphics
import CryptoTokenKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import OpenDirectory
import Security

/// Zero-Lockout SmartCard Walk-Away Guard for macOS
///
/// Design invariants:
/// 1. ZERO LOCKOUT: Never sets or requires `enforceSmartCard`. Password and Touch ID
///    remain valid 100% of the time if the hardware token is lost or left behind.
/// 2. ZERO POLLING: Event-driven via Apple CryptoTokenKit `TKTokenWatcher` (0.0% idle CPU).
/// 3. PAIRED-KEY ONLY: Reads OpenDirectory `;tokenidentity;<SHA1>` for the current macOS
///    user and matches against the inserted PIV token's certificate public-key hashes.
///    Unplugging an unpaired security key never false-locks the screen.
/// 4. DOCK DEBOUNCE: Waits 400ms on removal and re-checks `watcher.tokenIDs` so transient
///    Thunderbolt/USB hub micro-resets do not false-lock while typing.
/// 5. EVERYTHING KEEPS RUNNING: Locks only the GUI session (`SACLockScreenImmediate`,
///    equivalent to Ctrl+Cmd+Q, with automatic `ScreenSaverEngine` fallback), and wakes
///    sleeping displays straight to the PIN / Touch ID prompt on re-insertion.

final class Logger {
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func log(_ msg: String) {
        let line = "[\(iso.string(from: Date()))] \(msg)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

func warnIfEnforceSmartCardEnabled() {
    if let val = CFPreferencesCopyAppValue("enforceSmartCard" as CFString,
                                           "com.apple.security.smartcard" as CFString) as? Bool,
       val == true {
        Logger.log("WARNING: com.apple.security.smartcard enforceSmartCard=true detected! Set to false to preserve Touch ID & password fallback.")
    }
}

func pairedTokenHashesForCurrentUser() -> Set<String> {
    var hashes = Set<String>()
    guard let session = ODSession.default(),
          let node = try? ODNode(session: session, type: ODNodeType(kODNodeTypeLocalNodes)),
          let query = try? ODQuery(
              node: node,
              forRecordTypes: kODRecordTypeUsers,
              attribute: kODAttributeTypeRecordName,
              matchType: ODMatchType(kODMatchEqualTo),
              queryValues: NSUserName(),
              returnAttributes: [kODAttributeTypeAuthenticationAuthority],
              maximumResults: 1
          ),
          let records = try? query.resultsAllowingPartial(false) as? [ODRecord],
          let rec = records.first,
          let authorities = try? rec.values(forAttribute: kODAttributeTypeAuthenticationAuthority) as? [String]
    else {
        return hashes
    }

    for entry in authorities {
        // Format: ";tokenidentity;<40-CHAR-HEX-SHA1-PUBKEY-HASH>"
        let parts = entry.split(separator: ";", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0].lowercased() == "tokenidentity" {
            hashes.insert(String(parts[1]).uppercased())
        }
    }
    return hashes
}

func publicKeyHashes(forTokenID tokenID: String) -> Set<String> {
    var out = Set<String>()
    let query: [CFString: Any] = [
        kSecClass: kSecClassCertificate,
        kSecAttrTokenID: tokenID,
        kSecMatchLimit: kSecMatchLimitAll,
        kSecReturnAttributes: true,
    ]
    var ref: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &ref)
    if status == errSecSuccess, let items = ref as? [[CFString: Any]] {
        for item in items {
            if let pkHash = item[kSecAttrPublicKeyHash] as? Data {
                out.insert(pkHash.map { String(format: "%02X", $0) }.joined())
            }
        }
    }
    return out
}

func isScreenAlreadyLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
        return false
    }
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
        return locked
    }
    if let lockedNum = dict["CGSSessionScreenIsLocked"] as? Int {
        return lockedNum != 0
    }
    return false
}

func lockScreenPreservingSession() {
    if isScreenAlreadyLocked() {
        Logger.log("Screen is already locked; skipping lock call.")
        return
    }

    typealias LockFn = @convention(c) () -> Void
    let fwPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    if let handle = dlopen(fwPath, RTLD_LAZY),
       let sym = dlsym(handle, "SACLockScreenImmediate") {
        let lockFn = unsafeBitCast(sym, to: LockFn.self)
        Logger.log("Paired SmartCard removed — locking screen immediately via SACLockScreenImmediate (all apps keep running).")
        lockFn()
        dlclose(handle)
        return
    }

    Logger.log("SACLockScreenImmediate unavailable — falling back to ScreenSaverEngine.")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-a", "ScreenSaverEngine"]
    try? proc.run()
}

func wakeDisplayForUnlockPrompt() {
    var assertionID: IOPMAssertionID = 0
    let rc = IOPMAssertionDeclareUserActivity(
        "SmartCard Inserted" as CFString,
        kIOPMUserActiveLocal,
        &assertionID
    )
    if rc == kIOReturnSuccess, assertionID != 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            IOPMAssertionRelease(assertionID)
        }
    }
}

@MainActor
final class SmartCardGuard {
    private let watcher = TKTokenWatcher()
    private var armedTokens = Set<String>()
    private var knownPairedTokenIDs = Set<String>()
    private let debounceSeconds: TimeInterval = 0.40

    func start() {
        warnIfEnforceSmartCardEnabled()
        let paired = pairedTokenHashesForCurrentUser()
        Logger.log("ithelp-smartcard-guard started for user=\(NSUserName()), pairedIdentityCount=\(paired.count)")

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                for tid in self.watcher.tokenIDs {
                    self.handleInsertion(tokenID: tid, attempt: 1)
                }
            }
        }

        watcher.setInsertionHandler { [weak self] tokenID in
            Task { @MainActor in
                self?.handleInsertion(tokenID: tokenID, attempt: 1)
            }
        }
        for tid in watcher.tokenIDs {
            handleInsertion(tokenID: tid, attempt: 1)
        }
    }

    private func handleInsertion(tokenID: String, attempt: Int) {
        // Ignore Secure Enclave virtual tokens
        if tokenID.hasPrefix("com.apple.setoken") {
            return
        }
        guard !armedTokens.contains(tokenID), watcher.tokenIDs.contains(tokenID) else { return }

        let lockedNow = isScreenAlreadyLocked()
        let paired = pairedTokenHashesForCurrentUser()
        let tokenHashes = publicKeyHashes(forTokenID: tokenID)

        // While the screen is locked, SecItemCopyMatching returns empty (-25308 interaction not allowed).
        // If this exact tokenID was already verified in this session, re-arm immediately and wake displays
        // to the PIN/Touch ID prompt; otherwise wait for com.apple.screenIsUnlocked to verify it.
        if tokenHashes.isEmpty {
            if knownPairedTokenIDs.contains(tokenID) {
                armToken(tokenID: tokenID, reason: "known-paired token inserted while screen locked")
                if lockedNow {
                    wakeDisplayForUnlockPrompt()
                }
                return
            }
            if lockedNow {
                Logger.log("Token \(tokenID) inserted while screen locked; will verify on unlock.")
                wakeDisplayForUnlockPrompt()
                return
            }
            if attempt < 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.handleInsertion(tokenID: tokenID, attempt: attempt + 1)
                }
                return
            }
        }

        let matched = paired.intersection(tokenHashes)

        guard !matched.isEmpty else {
            Logger.log("Ignored unpaired token insertion: \(tokenID)")
            return
        }

        knownPairedTokenIDs.insert(tokenID)
        armToken(tokenID: tokenID, reason: "matched=\(matched.joined(separator: ","))")
        if lockedNow {
            wakeDisplayForUnlockPrompt()
        }
    }

    private func armToken(tokenID: String, reason: String) {
        guard !armedTokens.contains(tokenID) else { return }
        armedTokens.insert(tokenID)
        Logger.log("Armed pull-to-lock for paired token: \(tokenID) (\(reason))")

        watcher.addRemovalHandler({ [weak self] removedID in
            Task { @MainActor in
                self?.handleRemoval(tokenID: removedID)
            }
        }, forTokenID: tokenID)
    }

    private func handleRemoval(tokenID: String) {
        armedTokens.remove(tokenID)
        Logger.log("Detected removal of paired token \(tokenID); verifying after \(Int(debounceSeconds * 1000))ms debounce...")

        DispatchQueue.main.asyncAfter(deadline: .now() + debounceSeconds) { [weak self] in
            guard let self else { return }
            if self.watcher.tokenIDs.contains(tokenID) {
                Logger.log("Token \(tokenID) re-enumerated within debounce window; ignoring transient USB glitch.")
                self.handleInsertion(tokenID: tokenID, attempt: 1)
                return
            }
            lockScreenPreservingSession()
        }
    }
}

let guardDaemon = MainActor.assumeIsolated {
    let g = SmartCardGuard()
    g.start()
    return g
}
withExtendedLifetime(guardDaemon) {
    RunLoop.main.run()
}
