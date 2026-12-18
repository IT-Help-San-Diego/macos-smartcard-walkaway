// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import Foundation

/// Whether launchd has been told not to start a job, as reported by
/// `launchctl print-disabled gui/<uid>`.
///
/// This is one of two ways macOS can keep a background item from starting. The other is the
/// Background Task Management decision behind System Settings > General > Login Items, which
/// this tool has no supported way to read. So `.on` and `.noOverride` mean "launchd is not
/// blocking it", never "it is certain to start".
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

/// Reads the Login Items decision for one job out of `sfltool dumpbtm` output.
///
/// This is the switch in System Settings > General > Login Items & Extensions. On macOS 27.3 it
/// is invisible to `launchctl print-disabled`, and this output is the only place it was found.
/// Apple documents the command but not its format, so this reads as little as it can: the
/// record whose `Identifier:` is the job's label (seen as `8.<label>`), and the first word
/// inside the brackets of that record's `Disposition:` line. Anything it does not recognise
/// gives nil ("cannot tell"), never a guess.
///
/// - Returns: `.on` or `.off` when every matching record for `uid` agrees; `.noOverride` when
///   the job is not listed; nil when a matching record could not be understood or records disagree.
public func loginItemSwitch(fromDumpBTM output: String, label: String, uid: UInt32) -> StartupSwitch? {
    struct Record { var uid: UInt32?; var fields: [String: String] = [:] }
    var records: [Record] = []
    var current: Record?
    var sectionUID: UInt32?

    func finish() {
        if let record = current { records.append(record) }
        current = nil
    }

    for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            finish()
        } else if line.hasPrefix("#") {                 // " #6:" starts a record
            finish()
            current = Record(uid: sectionUID)
        } else if current != nil {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            current?.fields[key] = value
        } else if let found = uidNamed(in: line) {      // a heading between groups of records
            sectionUID = found
        }
    }
    finish()

    let mine = records.filter { record in
        guard let identifier = record.fields["Identifier"] else { return false }
        guard identifier == label || identifier.hasSuffix("." + label) else { return false }
        return record.uid == nil || record.uid == uid
    }
    if mine.isEmpty { return .noOverride }

    var answers: [StartupSwitch] = []
    for record in mine {
        guard let disposition = record.fields["Disposition"],
              let open = disposition.firstIndex(of: "["),
              let close = disposition.firstIndex(of: "]"), open < close,
              let first = disposition[disposition.index(after: open)..<close].split(separator: ",").first
        else { return nil }
        switch first.trimmingCharacters(in: .whitespaces) {
        case "enabled": answers.append(.on)
        case "disabled": answers.append(.off)
        default: return nil
        }
    }
    guard let first = answers.first, answers.allSatisfy({ $0 == first }) else { return nil }
    return first
}

/// The number after the word "UID" in a heading line, if the line has one. "UUID" does not count.
private func uidNamed(in line: String) -> UInt32? {
    var search = line[...]
    while let range = search.range(of: "UID") {
        let standsAlone = range.lowerBound == line.startIndex || !line[line.index(before: range.lowerBound)].isLetter
        if standsAlone {
            let digits = line[range.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "=" }.prefix { $0.isNumber }
            if let value = UInt32(digits) { return value }
        }
        search = line[range.upperBound...]
    }
    return nil
}
