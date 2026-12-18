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

let guardVersion = "0.3.0-dev"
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
func pairedTokenHashes(forUser user: String = NSUserName()) -> Set<String> {
    var hashes = Set<String>()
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
          let records = try? query.resultsAllowingPartial(false) as? [ODRecord],
          let record = records.first,
          let authorities = try? record.values(forAttribute: kODAttributeTypeAuthenticationAuthority) as? [String]
    else {
        return hashes
    }
    for entry in authorities {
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
            if let hash = item[kSecAttrPublicKeyHash] as? Data {
                out.insert(hash.map { String(format: "%02X", $0) }.joined())
            }
        }
    }
    return (out, status)
}

/// Compares the certificates on a token with the current account's paired identities.
func verifyToken(_ tokenID: String) -> (result: Verification, status: OSStatus) {
    let (hashes, status) = publicKeyHashes(forTokenID: tokenID)
    if hashes.isEmpty { return (.unreadable, status) }
    return (pairedTokenHashes().isDisjoint(with: hashes) ? .unmatched : .matched, status)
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

/// The Login Items switch for the guard, read from `sfltool dumpbtm`, or nil if the tool could
/// not be run, took too long, or printed something this code does not understand.
/// On macOS 27.3 this is the only place the switch's state was found.
func guardLoginItemSwitch(uid: uid_t) -> StartupSwitch? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sfltool")
    process.arguments = ["dumpbtm"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice   // never sit waiting for someone to type
    do { try process.run() } catch { return nil }
    // If it wants something it cannot have (a password, say), do not hang the status command.
    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    watchdog.cancel()
    guard process.terminationStatus == 0 else { return nil }
    return loginItemSwitch(fromDumpBTM: String(decoding: data, as: UTF8.self), label: guardLaunchLabel, uid: uid)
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
