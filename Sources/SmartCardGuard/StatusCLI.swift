// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import Foundation
import WalkAwayCore

/// `--status [--json]`: reports what the RUNNING guard says, and says so plainly when no guard
/// is running. Exit codes: 0 armed, 1 running but not armed, 2 error state, 3 guard not running.
///
/// When run as root (as MDM agents do) it reports on the user logged in at the console.
func runStatusCLI(asJSON: Bool) -> Never {
    var user = NSUserName()
    var home = NSHomeDirectory()
    var uid = getuid()
    if getuid() == 0, let console = consoleUser(), let consoleHome = NSHomeDirectoryForUser(console) {
        user = console
        home = consoleHome
        if let entry = getpwnam(console) { uid = entry.pointee.pw_uid }
    }
    let installed = guardIsInstalled(home: home)
    let startup = guardStartupSwitch(uid: uid)

    let saved = StateFile.read(home: home)
    let running = saved.map { processIsGuard(pid: $0.pid) } ?? false
    // Only asked when the guard is not running: a running guard was plainly allowed to start,
    // and sfltool can take seconds (on a CI machine it never answered at all).
    let loginItem = running ? nil : guardLoginItemSwitch(uid: uid)

    let state: String
    let summary: String
    let exitCode: Int32
    if let saved, running {
        state = saved.state
        summary = saved.summary
        if state == "ARMED" {
            exitCode = 0
        } else if state.hasPrefix("ERROR") {
            exitCode = 2
        } else {
            exitCode = 1
        }
    } else {
        state = "AGENT_NOT_RUNNING"
        let notLocking = "Pulling the key will NOT lock this Mac."
        if !installed {
            summary = "The walk-away guard is not installed for \(user). \(notLocking) To install it, run scripts/install.sh."
        } else if loginItem == .off {
            summary = "The walk-away guard is installed for \(user) but is SWITCHED OFF in Login Items, so macOS will not run it. \(notLocking) To turn it back on: open \(loginItemsWhere) and switch 'ithelp-smartcard-guard' on. It starts again at once."
        } else if startup == .off {
            summary = "The walk-away guard is installed for \(user) but has been SWITCHED OFF, so macOS did not start it. \(notLocking) To turn it back on, run scripts/install.sh again."
        } else {
            // Seen on macOS 27.3: switching the item off in Login Items stops the guard at once
            // and keeps it from starting, while launchd still lists it as enabled. So this is
            // the likeliest cause, and it goes first.
            summary = "The walk-away guard is installed for \(user) but is not running. \(notLocking) Most likely it has been switched off: open \(loginItemsWhere) and switch 'ithelp-smartcard-guard' on. It starts again at once. (macOS does not tell this tool when that switch is off, so this is the first thing to check, not a certainty.) If the switch is already on, log out and back in."
        }
        exitCode = 3
    }

    var payload: [String: Any] = [
        "state": state,
        "summary": summary,
        "user": user,
        "agent_running": running,
        "cli_version": guardVersion,
        "paired_identity_count": pairedTokenHashes(forUser: user).count,
        "lock_function_available": LockBackend.canResolveSymbol(),
        "enforce_smartcard": isEnforceSmartCardEnabled(),
        "installed": installed,
        // What launchd says, and only that. "no" does NOT mean the Login Items switch is on.
        "launchd_disabled": startup.map { $0 == .off ? "yes" : "no" } ?? "unknown",
        // The switch in System Settings > General > Login Items, as `sfltool dumpbtm` lists it.
        "login_item": running ? "not_checked" : (loginItem?.rawValue ?? "unknown"),
    ]
    if let saved, running {
        payload["agent_version"] = saved.version
        payload["agent_pid"] = Int(saved.pid)
        payload["armed_keys"] = saved.armedKeys
        payload["present_keys"] = saved.presentKeys
        payload["agent_started_at"] = saved.startedAt
        payload["state_updated_at"] = saved.updatedAt
        if let at = saved.lastLockAt { payload["last_lock_at"] = at }
        if let confirmed = saved.lastLockConfirmed { payload["last_lock_confirmed"] = confirmed }
    }

    if asJSON {
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
    } else {
        print("state: \(state)")
        print(summary)
        for key in payload.keys.sorted() where key != "state" && key != "summary" {
            print("\(key): \(payload[key]!)")
        }
    }
    exit(exitCode)
}
#endif
