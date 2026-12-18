// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import Foundation

/// Whether launchd has been told not to start a job, as reported by
/// `launchctl print-disabled gui/<uid>`.
///
/// This is one of two ways macOS can keep a background item from starting. The other is the
/// switch in System Settings > General > Login Items. The only command found that shows that
/// one, `sfltool dumpbtm`, asks for administrator rights every time it runs, so this project
/// does not call it. `.on` and `.noOverride` therefore mean "launchd is not blocking it",
/// never "it is certain to start".
public enum StartupSwitch: String, Equatable, Sendable {
    /// launchd lists the job as disabled. It will not start at login.
    case off
    /// launchd lists the job as enabled.
    case on
    /// launchd has no entry for the job, which is the normal state for a job never disabled.
    case noOverride = "not_overridden"
}

/// Reads one job's line out of `launchctl print-disabled` output.
///
/// Two spellings have shipped: `"label" => disabled` / `=> enabled` (current) and
/// `"label" => true` / `=> false` (older, where true means disabled). Anything else on the
/// job's line is treated as no override, because guessing "off" would send people to fix a
/// setting that is fine.
public func startupSwitch(fromPrintDisabled output: String, label: String) -> StartupSwitch {
    let quoted = "\"\(label)\""
    for rawLine in output.split(whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix(quoted), let arrow = line.range(of: "=>") else { continue }
        let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        switch value {
        case "disabled", "true": return .off
        case "enabled", "false": return .on
        default: return .noOverride
        }
    }
    return .noOverride
}
