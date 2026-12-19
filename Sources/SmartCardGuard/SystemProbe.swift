// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import OpenDirectory
import Security
import SystemConfiguration
import WalkAwayCore

let guardVersion = "0.4.1"
let guardLabel = "tech.it-help.smartcard-guard"
let guardBinaryName = "ithelp-smartcard-guard"

enum Log {
    static func write(_ message: String) {
        let stamp = Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        FileHandle.standardOutput.write(Data("[\(stamp)] \(message)\n".utf8))
    }

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ithelp-smartcard-guard.log")
    }
}

/// Undocumented interface 1 of 3: `SACLockScreenImmediate` in the private login.framework.
enum LockBackend {
    static let frameworkPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"

    static func canResolveSymbol() -> Bool {
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else { return false }
        defer { dlclose(handle) }
        return dlsym(handle, "SACLockScreenImmediate") != nil
    }

    /// Asks macOS to lock. A `true` result means the call was made, not that the screen locked;
    /// the guard checks the lock state separately afterwards.
    @discardableResult
    static func lockImmediate() -> Bool {
        typealias LockFunction = @convention(c) () -> Void
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else { return false }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "SACLockScreenImmediate") else { return false }
        unsafeBitCast(symbol, to: LockFunction.self)()
        return true
    }
}

func isEnforceSmartCardEnabled() -> Bool {
    let value = CFPreferencesCopyAppValue("enforceSmartCard" as CFString, "com.apple.security.smartcard" as CFString)
    return (value as? Bool) ?? false
}

/// SHA-1 public-key hashes of the smart cards paired with a local account, read from the
/// account's `;tokenidentity;<hash>` AuthenticationAuthority entries.
///
/// `nil` means the account's record could not be read (an Open Directory error), which says
/// nothing about pairing. An account that was read and has no paired card gives an empty set.
/// The difference matters: "could not read" must never be taken for "not paired", because
/// "not paired" twice in a row disarms an armed key.
func readPairedTokenHashes(forUser user: String = NSUserName()) -> Set<String>? {
    guard let session = ODSession.default(),
          let node = try? ODNode(session: session, type: ODNodeType(kODNodeTypeLocalNodes)),
          let query = try? ODQuery(
              node: node,
              forRecordTypes: kODRecordTypeUsers,
              attribute: kODAttributeTypeRecordName,
              matchType: ODMatchType(kODMatchEqualTo),
              queryValues: user,
              returnAttributes: [kODAttributeTypeAuthenticationAuthority],
              maximumResults: 1
          ),
          let records = try? query.resultsAllowingPartial(false) as? [ODRecord]
    else {
        return nil
    }
    var hashes = Set<String>()
    guard let record = records.first else {
        return hashes // no such local account: nothing is paired to it
    }
    guard let authorities = try? record.values(forAttribute: kODAttributeTypeAuthenticationAuthority) as? [String] else {
        return nil
    }
    for entry in authorities {
        let parts = entry.split(separator: ";", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0].lowercased() == "tokenidentity" {
            hashes.insert(String(parts[1]).uppercased())
        }
    }
    return hashes
}

/// The same, for counting and display: a record that could not be read counts as none.
func pairedTokenHashes(forUser user: String = NSUserName()) -> Set<String> {
    readPairedTokenHashes(forUser: user) ?? []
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
            if let hash = item[kSecAttrPublicKeyHash] as? Data {
                out.insert(hash.map { String(format: "%02X", $0) }.joined())
            }
        }
    }
    return (out, status)
}

/// Compares the certificates on a token with the current account's paired identities.
///
/// `.unmatched` is returned only when both sides were read: the token's certificates and the
/// account's paired identities. If either could not be read the answer is `.unreadable`.
/// `pairingListReadable` is false when it was the account's side that failed.
func verifyToken(_ tokenID: String) -> (result: Verification, status: OSStatus, pairingListReadable: Bool) {
    let (hashes, status) = publicKeyHashes(forTokenID: tokenID)
    if hashes.isEmpty { return (.unreadable, status, true) }
    guard let paired = readPairedTokenHashes() else { return (.unreadable, status, false) }
    return (paired.isDisjoint(with: hashes) ? .unmatched : .matched, status, true)
}

/// Undocumented interface 2 of 3: the `CGSSessionScreenIsLocked` key of the public
/// `CGSessionCopyCurrentDictionary()`.
func isScreenLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let locked = session["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let locked = session["CGSSessionScreenIsLocked"] as? Int { return locked != 0 }
    return false
}

func wakeDisplayForUnlockPrompt() {
    var assertion: IOPMAssertionID = 0
    let result = IOPMAssertionDeclareUserActivity("Smart card inserted" as CFString, kIOPMUserActiveLocal, &assertion)
    let held = assertion
    if result == kIOReturnSuccess, held != 0 {
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
            IOPMAssertionRelease(held)
        }
    }
}

/// Whether the main display is powered down.
func displayIsAsleep() -> Bool {
    CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

/// "immediate", "300 seconds", "off"... as reported by `sysadminctl -screenLock status`, or nil
/// if the tool could not be run or its output was not understood.
func screenLockDelayDescription() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
    process.arguments = ["-screenLock", "status"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe // sysadminctl reports on stderr
    do { try process.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    if let range = text.range(of: "screenLock delay is ") {
        return text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if text.contains("screenLock is off") { return "off" }
    return nil
}

let guardLaunchLabel = "tech.it-help.smartcard-guard"
let loginItemsWhere = "System Settings > General > Login Items & Extensions"
/// People look in the wrong place: the guard is not in the short list at the top of that page.
let loginItemsHint = "It is not in the short 'Open at Login' list at the top of that page: scroll down to the long list of background items."

/// Whether the per-user start-up file for the guard exists in `home`.
func guardIsInstalled(home: String) -> Bool {
    FileManager.default.fileExists(atPath: home + "/Library/LaunchAgents/\(guardLaunchLabel).plist")
}

/// What launchd says about starting the guard for `uid`, or nil if launchctl could not be run.
/// See `StartupSwitch`: this cannot see the separate Login Items decision.
func guardStartupSwitch(uid: uid_t) -> StartupSwitch? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = ["print-disabled", "gui/\(uid)"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return startupSwitch(fromPrintDisabled: String(decoding: data, as: UTF8.self), label: guardLaunchLabel)
}

/// Whether launchd has the guard loaded in `uid`'s login session, or nil if launchctl could not
/// be run. The job stays loaded for the whole login session, even after
/// a quit from the menu, so "installed but not loaded" means macOS or the person
/// stopped it; the usual way is the switch in Login Items.
func guardIsLoadedInLaunchd(uid: uid_t) -> Bool? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = ["print", "gui/\(uid)/\(guardLaunchLabel)"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

/// The user logged in at the console, for when `--status` is run by root (MDM agents).
func consoleUser() -> String? {
    var uid: uid_t = 0
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
          !name.isEmpty, name != "loginwindow", name != "root"
    else { return nil }
    return name
}

/// True if `pid` is alive and is a copy of this guard (not some unrelated process that
/// happened to reuse the number).
func processIsGuard(pid: Int32) -> Bool {
    guard pid > 0, pid != getpid() else { return false }
    var buffer = [CChar](repeating: 0, count: 4096)
    let length = buffer.withUnsafeMutableBufferPointer { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
    guard length > 0 else { return false }
    let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    return (path as NSString).lastPathComponent == guardBinaryName
}
#endif
