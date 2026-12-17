// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import Foundation

/// `--status [--json]`: reports what the RUNNING guard says, and says so plainly when no guard
/// is running. Exit codes: 0 armed, 1 running but not armed, 2 error state, 3 guard not running.
///
/// When run as root (as MDM agents do) it reports on the user logged in at the console.
func runStatusCLI(asJSON: Bool) -> Never {
    var user = NSUserName()
    var home = NSHomeDirectory()
    if getuid() == 0, let console = consoleUser(), let consoleHome = NSHomeDirectoryForUser(console) {
        user = console
        home = consoleHome
    }

    let saved = StateFile.read(home: home)
    let running = saved.map { processIsGuard(pid: $0.pid) } ?? false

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
        summary = "The walk-away guard is not running for \(user). Pulling the key will NOT lock this Mac."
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
