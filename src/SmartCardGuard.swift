// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import AppKit
import CoreGraphics
import CryptoTokenKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import OpenDirectory
import Security

let guardVersion = "0.2.0"

enum Logger {
    static func log(_ msg: String) {
        let ts = Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        let line = "[\(ts)] \(msg)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

enum LockBackend {
    static let frameworkPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"

    static func canResolveSymbol() -> Bool {
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else { return false }
        let sym = dlsym(handle, "SACLockScreenImmediate")
        dlclose(handle)
        return sym != nil
    }

    static func lockImmediate() -> Bool {
        typealias LockFn = @convention(c) () -> Void
        guard let handle = dlopen(frameworkPath, RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate")
        else {
            Logger.log("ERROR: SACLockScreenImmediate unavailable at lock time.")
            return false
        }
        let lockFn = unsafeBitCast(sym, to: LockFn.self)
        Logger.log("Paired SmartCard removed — locking screen via SACLockScreenImmediate (session stays running).")
        lockFn()
        dlclose(handle)
        return true
    }
}

func isEnforceSmartCardEnabled() -> Bool {
    if let val = CFPreferencesCopyAppValue(
        "enforceSmartCard" as CFString,
        "com.apple.security.smartcard" as CFString
    ) as? Bool {
        return val
    }
    return false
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

func publicKeyHashes(forTokenID tokenID: String) -> (hashes: Set<String>, status: OSStatus) {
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
    return (out, status)
}

/// Undocumented key `CGSSessionScreenIsLocked` in public `CGSessionCopyCurrentDictionary()`.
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

func runStatusCLI(asJSON: Bool) -> Never {
    let watcher = TKTokenWatcher()
    let nonSetokens = watcher.tokenIDs.filter { !$0.hasPrefix("com.apple.setoken") }
    let paired = pairedTokenHashesForCurrentUser()
    let symbolOK = LockBackend.canResolveSymbol()
    let enforceOn = isEnforceSmartCardEnabled()

    var matchedTokens = [String]()
    for tid in nonSetokens {
        let (hashes, _) = publicKeyHashes(forTokenID: tid)
        if !paired.intersection(hashes).isEmpty {
            matchedTokens.append(tid)
        }
    }

    let state: String
    let exitCode: Int32
    if !symbolOK {
        state = "ERROR_SYMBOL_UNAVAILABLE"
        exitCode = 2
    } else if !matchedTokens.isEmpty {
        state = "ARMED_READY"
        exitCode = 0
    } else if !nonSetokens.isEmpty {
        state = "UNARMED_UNPAIRED_TOKEN_PRESENT"
        exitCode = 1
    } else {
        state = "UNARMED_NO_TOKEN"
        exitCode = 1
    }

    if asJSON {
        let payload: [String: Any] = [
            "version": guardVersion,
            "user": NSUserName(),
            "state": state,
            "lock_symbol_resolvable": symbolOK,
            "enforce_smartcard": enforceOn,
            "paired_identity_count": paired.count,
            "present_piv_tokens": nonSetokens,
            "matched_paired_tokens": matchedTokens,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    } else {
        print("version: \(guardVersion)")
        print("user: \(NSUserName())")
        print("state: \(state)")
        print("lock_symbol_resolvable: \(symbolOK)")
        print("enforce_smartcard: \(enforceOn)")
        print("paired_identity_count: \(paired.count)")
        print("present_piv_tokens: \(nonSetokens.joined(separator: ", "))")
        print("matched_paired_tokens: \(matchedTokens.joined(separator: ", "))")
    }
    exit(exitCode)
}

@MainActor
final class SmartCardGuard: NSObject {
    enum UIState {
        case unarmedNoToken
        case unarmedUnpairedToken
        case armed(count: Int)
        case locking
        case errorSymbolUnavailable
    }

    private let watcher = TKTokenWatcher()
    private var armedTokens = Set<String>()
    private var knownPairedTokenIDs = Set<String>()
    private var pendingRemovalGenerations = [String: UInt64]()
    private var generationCounter: UInt64 = 0
    private var warnedUnpairedTokens = Set<String>()
    private let debounceSeconds: TimeInterval = 0.40
    // ~30.75s stepped backoff for slow ctkd certificate publication at cold login
    private let retryDelays: [TimeInterval] = [0.25, 0.50, 1.0, 2.0, 4.0, 8.0, 15.0]
    private let showMenuBar: Bool
    private let symbolAvailable: Bool

    private var statusItem: NSStatusItem?
    private var stateMenuItem: NSMenuItem?
    private var detailMenuItem: NSMenuItem?

    init(showMenuBar: Bool) {
        self.showMenuBar = showMenuBar
        self.symbolAvailable = LockBackend.canResolveSymbol()
        super.init()
    }

    func start() {
        if isEnforceSmartCardEnabled() {
            Logger.log("WARNING: com.apple.security.smartcard enforceSmartCard=true detected! Set to false to preserve Touch ID & password fallback.")
        }

        if showMenuBar {
            setupMenuBar()
        }

        guard symbolAvailable else {
            Logger.log("CRITICAL: SACLockScreenImmediate symbol could not be resolved; refusing to arm (fail-open).")
            updateUI(.errorSymbolUnavailable)
            return
        }

        let paired = pairedTokenHashesForCurrentUser()
        Logger.log("ithelp-smartcard-guard v\(guardVersion) started for user=\(NSUserName()), pairedIdentityCount=\(paired.count)")
        refreshUIState()

        // Undocumented notification; used only as a trigger to re-verify physical CryptoTokenKit state.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rescanAllPresentTokens(reason: "screenIsUnlocked")
            }
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSystemSleep()
            }
        }
        wsnc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rescanAllPresentTokens(reason: "didWake")
            }
        }

        watcher.setInsertionHandler { [weak self] tokenID in
            Task { @MainActor in
                self?.handleInsertion(tokenID: tokenID, attempt: 0, pairingWaitRemaining: 60)
            }
        }
        for tid in watcher.tokenIDs {
            handleInsertion(tokenID: tid, attempt: 0, pairingWaitRemaining: 60)
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()

        let stateItem = NSMenuItem(title: "Walk-Away Guard: Starting…", action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        let detailItem = NSMenuItem(title: "Checking SmartCard state…", action: nil, keyEquivalent: "")
        detailItem.isEnabled = false
        menu.addItem(detailItem)

        menu.addItem(.separator())

        let lockNow = NSMenuItem(title: "Lock Screen Now", action: #selector(lockNowClicked), keyEquivalent: "")
        lockNow.target = self
        menu.addItem(lockNow)

        let rescan = NSMenuItem(title: "Re-Scan Paired SmartCards", action: #selector(rescanClicked), keyEquivalent: "")
        rescan.target = self
        menu.addItem(rescan)

        item.menu = menu
        self.statusItem = item
        self.stateMenuItem = stateItem
        self.detailMenuItem = detailItem
        updateUI(.unarmedNoToken)
    }

    @objc private func lockNowClicked() {
        if !isScreenAlreadyLocked() {
            _ = LockBackend.lockImmediate()
        }
    }

    @objc private func rescanClicked() {
        rescanAllPresentTokens(reason: "manual-menu-rescan")
    }

    private func updateUI(_ state: UIState) {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let a11yLabel: String
        let stateText: String
        let detailText: String
        let pairedCount = pairedTokenHashesForCurrentUser().count

        switch state {
        case .armed(let count):
            symbolName = "lock.shield.fill"
            a11yLabel = "SmartCard Walk-Away Armed"
            stateText = "Armed — Walk-Away Lock Active"
            detailText = "\(count) paired SmartCard present (\(pairedCount) paired on account)"
        case .locking:
            symbolName = "lock.rotation"
            a11yLabel = "SmartCard Removed — Locking"
            stateText = "Locking…"
            detailText = "SmartCard removed; verifying debounce window"
        case .unarmedUnpairedToken:
            symbolName = "exclamationmark.lock"
            a11yLabel = "SmartCard Unarmed — Unpaired Key Present"
            stateText = "Unarmed — Unpaired SmartCard Inserted"
            detailText = "Inserted key does not match this Mac account (\(pairedCount) paired)"
        case .unarmedNoToken:
            symbolName = "lock.open"
            a11yLabel = "SmartCard Unarmed"
            stateText = "Unarmed — No Paired SmartCard Inserted"
            detailText = "Insert paired SmartCard to arm (\(pairedCount) paired on account)"
        case .errorSymbolUnavailable:
            symbolName = "xmark.octagon.fill"
            a11yLabel = "SmartCard Guard Error"
            stateText = "Disabled — Lock API Unavailable"
            detailText = "SACLockScreenImmediate could not be resolved on this macOS build"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: a11yLabel) {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.title = a11yLabel
        }
        button.toolTip = "\(stateText) — \(detailText)"
        stateMenuItem?.title = stateText
        detailMenuItem?.title = detailText
    }

    private func refreshUIState() {
        guard symbolAvailable else {
            updateUI(.errorSymbolUnavailable)
            return
        }
        if !armedTokens.isEmpty {
            updateUI(.armed(count: armedTokens.count))
            return
        }
        let nonSetokens = watcher.tokenIDs.filter { !$0.hasPrefix("com.apple.setoken") }
        if !nonSetokens.isEmpty {
            updateUI(.unarmedUnpairedToken)
        } else {
            updateUI(.unarmedNoToken)
        }
    }

    private func handleSystemSleep() {
        pendingRemovalGenerations.removeAll()
        if !armedTokens.isEmpty {
            Logger.log("System entering sleep; disarming until wake re-verification.")
            armedTokens.removeAll()
            refreshUIState()
        }
    }

    private func rescanAllPresentTokens(reason: String) {
        Logger.log("Re-scanning tokens (\(reason)); present=\(watcher.tokenIDs.count)")
        for tid in watcher.tokenIDs {
            handleInsertion(tokenID: tid, attempt: 0, pairingWaitRemaining: 15)
        }
        refreshUIState()
    }

    private func notifyUnpairedOnce(tokenID: String) {
        guard !warnedUnpairedTokens.contains(tokenID) else { return }
        warnedUnpairedTokens.insert(tokenID)
        Logger.log("WARNING: PIV token \(tokenID) is inserted, but is NOT paired to user \(NSUserName()). Walk-away lock remains UNARMED.")
    }

    private func handleInsertion(tokenID: String, attempt: Int, pairingWaitRemaining: Int) {
        guard symbolAvailable else { return }
        if tokenID.hasPrefix("com.apple.setoken") {
            return
        }
        pendingRemovalGenerations.removeValue(forKey: tokenID)
        guard !armedTokens.contains(tokenID), watcher.tokenIDs.contains(tokenID) else {
            refreshUIState()
            return
        }

        let lockedNow = isScreenAlreadyLocked()
        let paired = pairedTokenHashesForCurrentUser()
        let (tokenHashes, secStatus) = publicKeyHashes(forTokenID: tokenID)

        if tokenHashes.isEmpty {
            if knownPairedTokenIDs.contains(tokenID) {
                armToken(tokenID: tokenID, reason: "known-paired token inserted while screen locked (SecItem status=\(secStatus))")
                if lockedNow {
                    wakeDisplayForUnlockPrompt()
                }
                return
            }
            if lockedNow {
                Logger.log("Token \(tokenID) inserted while screen locked (SecItem status=\(secStatus)); waking display and awaiting unlock to verify.")
                wakeDisplayForUnlockPrompt()
                return
            }
            if attempt < retryDelays.count {
                let delay = retryDelays[attempt]
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.handleInsertion(tokenID: tokenID, attempt: attempt + 1, pairingWaitRemaining: pairingWaitRemaining)
                }
                return
            }
            Logger.log("Token \(tokenID) published zero readable PIV certificates after 30s backoff (SecItem status=\(secStatus)).")
            refreshUIState()
            return
        }

        let matched = paired.intersection(tokenHashes)
        guard !matched.isEmpty else {
            // During initial provisioning, the token is inserted BEFORE the user clicks 'Pair' in sc_auth.
            // Poll OpenDirectory every 2s for up to 2 minutes while the token stays inserted so the very
            // first walk-away after pairing is armed automatically.
            if pairingWaitRemaining > 0 {
                refreshUIState()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.handleInsertion(tokenID: tokenID, attempt: attempt, pairingWaitRemaining: pairingWaitRemaining - 1)
                }
                return
            }
            notifyUnpairedOnce(tokenID: tokenID)
            refreshUIState()
            return
        }

        warnedUnpairedTokens.remove(tokenID)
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
        refreshUIState()

        watcher.addRemovalHandler({ [weak self] removedID in
            Task { @MainActor in
                self?.handleRemoval(tokenID: removedID)
            }
        }, forTokenID: tokenID)
    }

    private func handleRemoval(tokenID: String) {
        guard armedTokens.remove(tokenID) != nil else { return }
        generationCounter &+= 1
        let gen = generationCounter
        pendingRemovalGenerations[tokenID] = gen
        updateUI(.locking)
        Logger.log("Detected removal of paired token \(tokenID); verifying after \(Int(debounceSeconds * 1000))ms debounce...")

        DispatchQueue.main.asyncAfter(deadline: .now() + debounceSeconds) { [weak self] in
            guard let self else { return }
            guard self.pendingRemovalGenerations[tokenID] == gen else { return }
            self.pendingRemovalGenerations.removeValue(forKey: tokenID)

            if self.watcher.tokenIDs.contains(tokenID) {
                Logger.log("Token \(tokenID) re-enumerated within debounce window; ignoring transient USB glitch.")
                self.handleInsertion(tokenID: tokenID, attempt: 0, pairingWaitRemaining: 10)
                return
            }
            if !isScreenAlreadyLocked() {
                _ = LockBackend.lockImmediate()
            } else {
                Logger.log("Screen is already locked; skipping lock call.")
            }
            self.refreshUIState()
        }
    }
}

let args = Set(CommandLine.arguments.dropFirst())
if args.contains("--version") || args.contains("-v") {
    print("ithelp-smartcard-guard \(guardVersion)")
    exit(0)
}
if args.contains("--status") {
    runStatusCLI(asJSON: args.contains("--json"))
}

let showMenuBar = !args.contains("--no-menubar")
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let guardDaemon = SmartCardGuard(showMenuBar: showMenuBar)
    guardDaemon.start()
    withExtendedLifetime(guardDaemon) {
        app.run()
    }
}
