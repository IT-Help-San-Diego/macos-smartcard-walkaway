// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

import XCTest
@testable import WalkAwayCore

final class StartupSwitchTests: XCTestCase {
    private let label = "tech.it-help.smartcard-guard"

    func testCurrentSpellingDisabled() {
        let output = """
        disabled services = {
        \t\t"com.apple.example" => enabled
        \t\t"tech.it-help.smartcard-guard" => disabled
        }
        """
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .off)
    }

    func testCurrentSpellingEnabled() {
        let output = "disabled services = {\n\t\t\"tech.it-help.smartcard-guard\" => enabled\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .on)
    }

    func testOlderSpellingTrueMeansDisabled() {
        let output = "disabled services = {\n\t\"tech.it-help.smartcard-guard\" => true\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .off)
        let enabled = "disabled services = {\n\t\"tech.it-help.smartcard-guard\" => false\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: enabled, label: label), .on)
    }

    func testAbsentJobIsNoOverride() {
        let output = "disabled services = {\n\t\t\"com.apple.example\" => disabled\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .noOverride)
        XCTAssertEqual(startupSwitch(fromPrintDisabled: "", label: label), .noOverride)
    }

    /// Another job whose name merely starts with ours must not be read as ours.
    func testLongerLabelIsNotMistakenForOurs() {
        let output = "disabled services = {\n\t\t\"tech.it-help.smartcard-guard.helper\" => disabled\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .noOverride)
    }

    /// A value this code does not know is never reported as "off".
    func testUnknownValueIsNotReportedAsOff() {
        let output = "disabled services = {\n\t\t\"tech.it-help.smartcard-guard\" => something-new\n}"
        XCTAssertEqual(startupSwitch(fromPrintDisabled: output, label: label), .noOverride)
    }

    // MARK: - sfltool dumpbtm

    /// Copied from a real Mac (macOS 27.3) with the guard switched on, including the record
    /// that followed it. Only the two file paths are shortened (they began with the user folder).
    private let realEnabled = """

     #6:
                     UUID: 6CB3CA5E-84C8-4622-9D79-50821C5C075A
                     Name: ithelp-smartcard-guard
           Developer Name: (null)
                     Type: legacy agent (0x10008)
                    Flags: [ legacy ] (0x1)
              Disposition: [enabled, allowed, not notified] (0x3)
               Identifier: 8.tech.it-help.smartcard-guard
                      URL: ~/Library/LaunchAgents/tech.it-help.smartcard-guard.plist
          Executable Path: ~/.local/libexec/ithelp-smartcard-guard
               Generation: 11
                 Last Use: 2026-12-17 20:23:47-08:00
        Parent Identifier: Unknown Developer

     #7:
                     UUID: 98092878-549C-4031-80A3-9A9AD0891280
                     Name: osascript
           Developer Name: (null)
                     Type: legacy agent (0x10008)
                    Flags: [ legacy ] (0x1)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 8.ai.hermes.gateway
    """

    func testRealOutputWithTheGuardSwitchedOn() {
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: realEnabled, label: label, uid: 501), .on)
    }

    /// The switched-off spelling is the one other people report; it has not been captured from
    /// this project's own Mac yet.
    func testDisabledDisposition() {
        let off = realEnabled.replacingOccurrences(
            of: "Disposition: [enabled, allowed, not notified] (0x3)",
            with: "Disposition: [disabled, allowed, notified] (0xa)")
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: off, label: label, uid: 501), .off)
    }

    /// The neighbouring record's "enabled" must not be read as ours.
    func testOnlyOurRecordCounts() {
        let off = realEnabled.replacingOccurrences(
            of: "Disposition: [enabled, allowed, not notified] (0x3)",
            with: "Disposition: [disabled, allowed, notified] (0xa)")
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: off, label: "ai.hermes.gateway", uid: 501), .on)
    }

    func testJobNotListed() {
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: realEnabled, label: "tech.example.absent", uid: 501), .noOverride)
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: "", label: label, uid: 501), .noOverride)
    }

    func testUnknownDispositionWordIsCannotTell() {
        let odd = realEnabled.replacingOccurrences(of: "[enabled, allowed, not notified]", with: "[paused, allowed]")
        XCTAssertNil(loginItemSwitch(fromDumpBTM: odd, label: label, uid: 501))
        let missing = realEnabled.replacingOccurrences(of: "Disposition: [enabled, allowed, not notified] (0x3)", with: "Something: else")
        XCTAssertNil(loginItemSwitch(fromDumpBTM: missing, label: label, uid: 501))
    }

    /// Records under another user's heading are not ours.
    func testAnotherUsersRecordIsIgnored() {
        let other = " Records for UID 502 : 1111\n" + realEnabled.replacingOccurrences(of: "[enabled,", with: "[disabled,")
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: other, label: label, uid: 501), .noOverride)
        let mineAfter = other + "\n\n Records for UID 501 : 2222\n" + realEnabled
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: mineAfter, label: label, uid: 501), .on)
    }

    func testTwoRecordsThatDisagreeAreCannotTell() {
        let off = realEnabled.replacingOccurrences(of: "[enabled, allowed, not notified]", with: "[disabled, allowed, notified]")
        XCTAssertNil(loginItemSwitch(fromDumpBTM: realEnabled + "\n\n" + off, label: label, uid: 501))
    }

    /// "UUID" contains the letters "UID" and must not be read as a user heading.
    func testUUIDIsNotAUserHeading() {
        let text = "UUID: 99\n" + realEnabled
        XCTAssertEqual(loginItemSwitch(fromDumpBTM: text, label: label, uid: 501), .on)
    }
}
