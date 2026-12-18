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

    /// The remedy for a launchctl disable is the matching launchctl command, in full.
    func testEnableCommandNamesTheUserAndTheJob() {
        XCTAssertEqual(launchdEnableCommand(uid: 501, label: label),
                       "launchctl enable gui/501/tech.it-help.smartcard-guard")
    }

    func testStartCommandNamesTheUserAndTheJob() {
        XCTAssertEqual(launchdStartCommand(uid: 501, label: label),
                       "launchctl kickstart gui/501/tech.it-help.smartcard-guard")
    }
}
