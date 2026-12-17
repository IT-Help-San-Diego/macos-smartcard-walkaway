// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import Foundation

/// What the running guard last said about itself. Written by the menu-bar agent on every state
/// change, read by `--status`. This is how `--status` reports the guard's real state instead of
/// re-deriving what the state ought to be.
struct AgentState: Codable, Equatable {
    var version: String
    var pid: Int32
    var user: String
    var state: String
    var summary: String
    var armedKeys: Int
    var presentKeys: Int
    var lockFunctionAvailable: Bool
    var startedAt: String
    var updatedAt: String
    var lastLockAt: String?
    var lastLockConfirmed: Bool?
}

enum StateFile {
    static func url(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/tech.it-help.smartcard-guard/state.json")
    }

    static func write(_ state: AgentState) {
        let target = url()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(state).write(to: target, options: .atomic)
        } catch {
            Log.write("WARNING: could not write state file: \(error.localizedDescription)")
        }
    }

    static func read(home: String) -> AgentState? {
        guard let data = try? Data(contentsOf: url(home: home)) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(AgentState.self, from: data)
    }
}
#endif
