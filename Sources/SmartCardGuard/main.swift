// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import AppKit

let arguments = Set(CommandLine.arguments.dropFirst())
let knownArguments: Set<String> = ["--version", "-v", "--status", "--json", "--no-menubar", "--copy-secret"]
let unknownArguments = arguments.subtracting(knownArguments)
if !unknownArguments.isEmpty {
    // An unrecognised option must never fall through to starting a second guard.
    FileHandle.standardError.write(Data("ithelp-smartcard-guard: unknown option \(unknownArguments.sorted().joined(separator: " "))\n".utf8))
    exit(64)
}
if arguments.contains("--version") || arguments.contains("-v") {
    print("ithelp-smartcard-guard \(guardVersion)")
    print("features: copy-secret")
    exit(0)
}
if arguments.contains("--copy-secret") {
    // Reads a secret from standard input and puts it on the clipboard, marked so that
    // clipboard-history apps skip it (the nspasteboard.org "concealed" convention) and so that
    // macOS does not offer it to the person's other devices (currentHostOnly).
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard let secret = String(data: input, encoding: .utf8), !secret.isEmpty else { exit(1) }
    let pasteboard = NSPasteboard.general
    pasteboard.prepareForNewContents(with: .currentHostOnly)
    let item = NSPasteboardItem()
    item.setString(secret, forType: .string)
    item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    exit(pasteboard.writeObjects([item]) ? 0 : 1)
}
if arguments.contains("--status") {
    runStatusCLI(asJSON: arguments.contains("--json"))
}

let showMenuBar = !arguments.contains("--no-menubar")
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = GuardController(showMenuBar: showMenuBar)
    controller.start()
    withExtendedLifetime(controller) {
        app.run()
    }
}
#else
print("ithelp-smartcard-guard runs on macOS only.")
#endif
