// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import AppKit

let arguments = Set(CommandLine.arguments.dropFirst())
if arguments.contains("--version") || arguments.contains("-v") {
    print("ithelp-smartcard-guard \(guardVersion)")
    exit(0)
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
