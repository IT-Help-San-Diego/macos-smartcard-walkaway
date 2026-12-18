// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

#if os(macOS)
import AppKit
import QuartzCore
import CryptoTokenKit
import Foundation
import WalkAwayCore

/// The ring colour for a state. One mid-tone per state, chosen to stand out on a dark menu
/// bar and still show on a light one, because the guard cannot tell which it is on: on the
/// owner's Mac (macOS 27.3, dark bar) the button reported a light appearance, and a version
/// that trusted it drew a black symbol on a black bar.
private func ringColour(for tint: StatusTint) -> NSColor {
    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }
    switch tint {
    case .protecting: return rgb(72, 172, 112)
    case .attention: return rgb(204, 132, 24)
    case .broken: return rgb(217, 83, 74)
    case .resting: return rgb(142, 142, 147)
    }
}

/// The state's symbol, centred in a square with room for a ring round it. It is a template
/// image, so macOS colours it for the menu bar exactly as it does the word beside it.
/// The picture is `ringGap` wider than it is tall: the symbol and its ring take the square on
/// the left, and the rest is the space before the word. Setting the gap here, and not with a
/// space character, keeps it the same whatever typeface the word is in.
private let ringGap: CGFloat = 1.5

private func glyphImage(symbol: String, side: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: side + ringGap, height: side), flipped: false) { rect in
        // Outline symbols sit better inside a ring than filled ones.
        let name = symbol.hasSuffix(".fill") ? String(symbol.dropLast(5)) : symbol
        let config = NSImage.SymbolConfiguration(pointSize: side * 0.5, weight: .semibold)
        if let glyph = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let size = glyph.size
            // The open lock's raised shackle sticks out to the right, so centring the whole
            // shape leaves its body right of centre (seen on the owner's Mac). Nudge it back.
            let nudge: CGFloat = name == "lock.open" ? -side * 0.06 : 0
            glyph.draw(in: NSRect(
                x: rect.minX + side / 2 - size.width / 2 + nudge, y: rect.midY - size.height / 2,
                width: size.width, height: size.height))
        }
        return true
    }
    image.isTemplate = true
    return image
}

/// The macOS side of the guard: it watches smart-card tokens, hands every event to `GuardCore`,
/// carries out what the core decides, and keeps the menu bar and the state file truthful.
/// It makes no lock decisions of its own.
@MainActor
final class GuardController: NSObject {
    private let watcher = TKTokenWatcher()
    private var core: GuardCore
    private let showMenuBar: Bool
    private let startedAt = Date()
    private let defaults = UserDefaults(suiteName: guardLabel) ?? .standard

    private var lastLockAt: Date?
    private var lastLockConfirmed: Bool?
    private var lastReadStatus: [String: OSStatus] = [:]
    private var pairingListUnreadableLogged = false
    private var lastWritten: AgentState?
    private var alertShowing = false
    private var welcomeScheduled = false

    private var statusItem: NSStatusItem?
    private var ringLayer: CAShapeLayer?
    private var stateMenuItem: NSMenuItem?
    private var detailMenuItem: NSMenuItem?
    private var lastLockMenuItem: NSMenuItem?

    init(showMenuBar: Bool) {
        self.showMenuBar = showMenuBar
        self.core = GuardCore(lockAvailable: LockBackend.canResolveSymbol())
        super.init()
    }

    // MARK: - Start-up

    func start() {
        Log.write("ithelp-smartcard-guard \(guardVersion) started for user=\(NSUserName()), pairedIdentities=\(pairedTokenHashes().count), lockFunction=\(core.lockAvailable)")
        if isEnforceSmartCardEnabled() {
            Log.write("WARNING: this Mac enforces smart-card login (enforceSmartCard=true). Password and Touch ID login are disabled by that policy, not by this guard.")
        }
        if showMenuBar {
            setupMenuBar()
        }

        // Undocumented interface 3 of 3: the screenIsUnlocked / screenIsLocked notification pair.
        // Any process can post them. All "unlocked" can cause is another certificate check; all
        // "locked" can do is mark a lock this guard itself just requested as confirmed.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.send(.screenUnlocked) }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.send(.screenLocked) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                Log.write("This Mac is going to sleep.")
                self?.send(.willSleep)
            }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                Log.write("This Mac woke from sleep.")
                self?.send(.didWake)
            }
        }

        // CryptoTokenKit calls these handlers on its own thread, not the main one. They are
        // marked @Sendable so Swift does not treat them as main-thread code; all they do is
        // hand the event to the main thread. (Seen on a real Mac as the runtime warning
        // "@MainActor function ... was not called on the main thread".)
        watcher.setInsertionHandler { @Sendable [weak self] tokenID in
            Task { @MainActor in self?.tokenAppeared(tokenID) }
        }
        for tokenID in presentTokens() {
            watchForRemoval(of: tokenID)
        }
        send(.start)
    }

    // MARK: - Events in

    private func presentTokens() -> Set<String> {
        Set(watcher.tokenIDs.filter { !$0.hasPrefix("com.apple.setoken") })
    }

    private func tokenAppeared(_ tokenID: String) {
        guard !tokenID.hasPrefix("com.apple.setoken") else { return }
        watchForRemoval(of: tokenID)
        send(.tokenInserted(tokenID))
    }

    /// Every present token gets a removal handler, paired or not. The core decides what a
    /// removal means, and it ignores duplicates.
    private func watchForRemoval(of tokenID: String) {
        guard watcher.tokenIDs.contains(tokenID) else { return }
        watcher.addRemovalHandler({ @Sendable [weak self] removed in
            Task { @MainActor in self?.send(.tokenRemoved(removed)) }
        }, forTokenID: tokenID)
    }

    private func send(_ event: Event) {
        let environment = Environment(presentTokens: presentTokens(), screenLocked: isScreenLocked())
        for effect in core.handle(event, env: environment) {
            perform(effect)
        }
        refresh()
    }

    // MARK: - Effects out

    private func perform(_ effect: Effect) {
        switch effect {
        case .verify(let tokenID, let generation):
            let (result, status, pairingListReadable) = verifyToken(tokenID)
            if !pairingListReadable {
                if !pairingListUnreadableLogged {
                    Log.write("Could not read this account's paired identities from Open Directory. That is not the same as \"not paired\": key \(tokenID) is treated as unreadable and keeps its current state.")
                }
            } else if result == .unreadable, lastReadStatus[tokenID] != status {
                Log.write("Key \(tokenID): certificates not readable yet (Security status \(status)).")
            }
            pairingListUnreadableLogged = !pairingListReadable
            lastReadStatus[tokenID] = status
            send(.verified(tokenID, generation: generation, result))

        case .schedule(let key, let delay):
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self?.send(.timer(key))
            }

        case .lock(let reason):
            lastLockAt = Date()
            lastLockConfirmed = nil
            Log.write("LOCKING: \(reason). Apps and sessions keep running.")
            if !LockBackend.lockImmediate() {
                Log.write("ERROR: the lock function could not be called.")
            }

        case .wakeDisplay:
            wakeDisplayAndCheck()

        case .lockConfirmed:
            lastLockConfirmed = true
            Log.write("Lock confirmed: the screen reports locked.")
            if !defaults.bool(forKey: "firstLockConfirmed") {
                defaults.set(true, forKey: "firstLockConfirmed")
                Log.write("First walk-away lock on this Mac confirmed.")
            }

        case .lockFailed:
            lastLockConfirmed = false
            Log.write("ERROR: a lock was requested but the screen never reported locked in the following seconds.")
            showLockFailedAlert()

        case .log(let message):
            Log.write(message)
        }
    }

    // MARK: - Menu bar

    private struct Presentation {
        var symbol: String
        var headline: String
        var detail: String
    }

    private func presentation(for state: DisplayState) -> Presentation {
        switch state {
        case .armed(let count):
            return Presentation(
                symbol: "lock.shield.fill",
                headline: "Armed. Pull your key to lock.",
                detail: count == 1 ? "Your paired key is plugged in." : "\(count) paired keys are plugged in.")
        case .locking:
            return Presentation(
                symbol: "lock.rotation",
                headline: "Key removed. Locking…", detail: "Plug it back in right away to cancel.")
        case .checking:
            return Presentation(
                symbol: "hourglass",
                headline: "Checking your key…",
                detail: "Not armed yet. This normally takes a few seconds.")
        case .awaitingUnlock:
            return Presentation(
                symbol: "lock.open",
                headline: "Not armed. Unlock to finish checking this key.",
                detail: "Keys can only be checked while the screen is unlocked.")
        case .keyUnreadable:
            return Presentation(
                symbol: "exclamationmark.triangle",
                headline: "Not armed. This key could not be read.",
                detail: "Unplug it and plug it back in, or choose Re-scan Keys.")
        case .keyUnpaired:
            return Presentation(
                symbol: "exclamationmark.triangle",
                headline: "Not armed. This key is not paired with your account.",
                detail: "Pulling it will not lock this Mac. See Check Setup…")
        case .noKey:
            return Presentation(
                symbol: "lock.open",
                headline: "Unarmed. No paired key plugged in.",
                detail: "Plug in your paired key to arm. Touch ID and your Mac login password always work.")
        case .lockUnavailable:
            return Presentation(
                symbol: "xmark.octagon.fill",
                headline: "Disabled. This macOS version has no usable lock function.",
                detail: "Pulling your key will NOT lock this Mac. Lock with Control-Command-Q.")
        case .lockFailed:
            return Presentation(
                symbol: "xmark.octagon.fill",
                headline: "The last walk-away lock could not be confirmed.",
                detail: "Choose Check Setup… to see what needs attention.")
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()

        func info(_ title: String) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            entry.isEnabled = false
            menu.addItem(entry)
            return entry
        }
        func action(_ title: String, _ selector: Selector) {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }

        stateMenuItem = info("Walk-Away Guard is starting…")
        detailMenuItem = info("")
        lastLockMenuItem = info("No walk-away lock yet since the guard started.")
        menu.addItem(.separator())
        action("Lock Screen Now", #selector(lockNowClicked))
        action("Check Setup…", #selector(checkSetupClicked))
        action("Re-scan Keys", #selector(rescanClicked))
        action("Open Log", #selector(openLogClicked))
        menu.addItem(.separator())
        action("Quit Walk-Away Guard…", #selector(quitClicked))
        menu.addItem(.separator())
        _ = info("Walk-Away Guard \(guardVersion)")

        item.menu = menu
        item.button?.imagePosition = .imageLeading
        statusItem = item
    }

    private func lastLockLine() -> String {
        guard let at = lastLockAt else { return "No walk-away lock yet since the guard started." }
        let time = at.formatted(date: .omitted, time: .shortened)
        switch lastLockConfirmed {
        case true?: return "Last walk-away lock: \(time), confirmed."
        case false?: return "Last walk-away lock: \(time), NOT confirmed."
        case nil: return "Last walk-away lock: \(time), checking…"
        }
    }

    /// Wakes the display so the unlock prompt shows, then looks three more times.
    ///
    /// Measured on a real Mac (guard log, 17 Dec 2026): with the key back in 2.2 s and 2.6 s
    /// after a lock, the first request did nothing, the main display was not yet reported
    /// asleep at 2 s, it was asleep at 5 s, and the request made then brought the screens
    /// back. So a request that lands while the monitors are still powering down is lost, and
    /// the display has to be asked again once it has finished going dark.
    private func wakeDisplayAndCheck() {
        wakeDisplayForUnlockPrompt()
        Log.write("Asked macOS to wake the display so the unlock prompt shows.")
        for delay in [2, 5, 9] {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard isScreenLocked(), displayIsAsleep() else { return }
                Log.write("The display is still dark \(delay) s later; asking macOS to wake it again.")
                wakeDisplayForUnlockPrompt()
            }
        }
    }

    /// Puts the ring round the symbol, wherever the button has laid the symbol out.
    private func placeRing() {
        guard let button = statusItem?.button, let cell = button.cell as? NSButtonCell,
              let ring = ringLayer else { return }
        // The ring goes round the square at the left of the picture, not the gap after it.
        let picture = cell.imageRect(forBounds: button.bounds)
        let around = NSRect(x: picture.minX, y: picture.minY, width: picture.height, height: picture.height)
            .insetBy(dx: 0.75, dy: 0.75)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = button.bounds
        ring.path = CGPath(ellipseIn: around, transform: nil)
        CATransaction.commit()
    }

    /// Brings the menu bar and the state file in line with the core. Called after every event.
    private func refresh() {
        let state = core.display
        let shown = presentation(for: state)

        if let button = statusItem?.button {
            // A ring in the state's colour around a small symbol, then the word. The symbol
            // and the word are left to macOS to colour for the bar; only the ring is ours.
            // It is as tall as the bar allows, which keeps it findable (the owner has low
            // vision and chose this from a board of options). Shape and word still change
            // with every state, so colour is never the only cue.
            let side = max(18, min(22, NSStatusBar.system.thickness - 2))
            button.image = glyphImage(symbol: shown.symbol, side: side)
            button.image?.accessibilityDescription = shown.headline
            // Spaced capitals in the system's monospaced face, like the read-outs other
            // menu-bar tools use. A plain semibold word looked heavy and generic beside them.
            let title = NSMutableAttributedString(
                string: state.menuWord.uppercased(),
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold),
                    .kern: 1.1,
                ])
            // A space in a monospaced face is as wide as a letter, which left a hole in the
            // middle of "NO KEY" (seen on the owner's Mac). Pull each space in.
            let plain = title.string as NSString
            for index in 0..<plain.length where plain.character(at: index) == 32 {
                title.addAttribute(.kern, value: -2.6, range: NSRange(location: index, length: 1))
            }
            button.attributedTitle = title
            button.wantsLayer = true
            button.layer?.borderWidth = 0
            if ringLayer == nil, let host = button.layer {
                let ring = CAShapeLayer()
                ring.fillColor = nil
                ring.lineWidth = 1.5
                host.addSublayer(ring)
                ringLayer = ring
            }
            ringLayer?.strokeColor = ringColour(for: state.tint).cgColor
            // The button's size changes with the word, so place the ring after layout.
            Task { @MainActor in self.placeRing() }
            button.toolTip = "Walk-Away Guard: \(shown.headline)"
        }
        stateMenuItem?.title = shown.headline
        detailMenuItem?.title = shown.detail
        lastLockMenuItem?.title = lastLockLine()

        var record = AgentState(
            version: guardVersion,
            pid: getpid(),
            user: NSUserName(),
            state: state.code,
            summary: shown.headline,
            armedKeys: core.armedTokens.count,
            presentKeys: presentTokens().count,
            lockFunctionAvailable: core.lockAvailable,
            startedAt: startedAt.ISO8601Format(),
            updatedAt: lastWritten?.updatedAt ?? "",
            lastLockAt: lastLockAt?.ISO8601Format(),
            lastLockConfirmed: lastLockConfirmed)
        if record != lastWritten {
            record.updatedAt = Date().ISO8601Format()
            StateFile.write(record)
            lastWritten = record
        }

        // The welcome waits for a settled state, so it never lands on top of the macOS pairing
        // dialog while a freshly provisioned key is still being checked.
        if state.isArmed || state == .noKey {
            showWelcomeOnFirstRun()
        }
    }

    // MARK: - Menu actions

    @objc private func lockNowClicked() {
        if !isScreenLocked() {
            LockBackend.lockImmediate()
        }
    }

    @objc private func rescanClicked() {
        Log.write("Re-scan requested from the menu.")
        send(.rescan)
    }

    /// Quitting is the person's right, and it must never be silent about what it costs.
    /// The start-up file tells launchd to restart the guard only after a failure, so a clean
    /// exit here stays quit until the next login, or until the start command is run.
    @objc private func quitClicked() {
        let start = launchdStartCommand(uid: getuid(), label: guardLaunchLabel)
        let choice = ask(
            title: "Quit the Walk-Away Guard?",
            text: "While it is quit, pulling your key will NOT lock this Mac.\n\nIt starts again by itself the next time you log in. To start it sooner, paste this into Terminal:\n\n\(start)\n\nYou do not need to type it: choosing Quit Guard copies it to your clipboard.\n\nTouch ID and your Mac login password keep working as always.",
            style: .warning,
            buttons: ["Cancel", "Quit Guard"],
            defaultButton: 0)
        guard choice == 1 else { return }
        // Seen on a real Mac (18 Dec 2026): the dialog breaks the command across two lines in
        // the middle of a word, and its text cannot be selected. Nobody should have to retype it.
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(start, forType: .string)
        Log.write("Quit from the menu by the person at this Mac. Pulling the key will NOT lock until the guard is started again.")
        if var record = lastWritten {
            record.state = quitFromMenuState
            record.summary = "Quit from its menu."
            record.updatedAt = Date().ISO8601Format()
            StateFile.write(record)
        }
        exit(0)
    }

    @objc private func openLogClicked() {
        NSWorkspace.shared.open(Log.fileURL)
    }

    @objc private func checkSetupClicked() {
        showSetupCheck()
    }

    // MARK: - Talking to the person

    /// Shows a dialog without blocking the event that asked for it. Returns the index of the
    /// button pressed, or nil if another dialog of ours was already up.
    ///
    /// `defaultButton` names the button that Return presses and that macOS highlights. It is
    /// needed when the safe choice is titled "Cancel": macOS gives a button with that title
    /// the Escape key and, as seen on a real Mac (18 Dec 2026), then highlights no button.
    private func ask(title: String, text: String, style: NSAlert.Style = .informational, buttons: [String],
                     defaultButton: Int? = nil) -> Int? {
        guard !alertShowing else { return nil }
        alertShowing = true
        defer { alertShowing = false }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = style
        // The guard is a bare program, not an app bundle, so macOS would show a generic folder
        // as the dialog's icon (seen in a screenshot of a real run). Use a shield instead.
        if let shield = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: "Walk-Away Guard") {
            let config = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
            alert.icon = shield.withSymbolConfiguration(config) ?? shield
        }
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        if let index = defaultButton, alert.buttons.indices.contains(index) {
            for (position, button) in alert.buttons.enumerated() where position != index && button.keyEquivalent == "\r" {
                button.keyEquivalent = ""
            }
            alert.buttons[index].keyEquivalent = "\r"
        }
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    private func showWelcomeOnFirstRun() {
        guard showMenuBar, !welcomeScheduled, !defaults.bool(forKey: "welcomeShown") else { return }
        welcomeScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            // Not now if the screen is locked or the state moved on; the next settled state retries.
            guard !isScreenLocked(), self.core.display.isArmed || self.core.display == .noKey else {
                self.welcomeScheduled = false
                return
            }
            let armed = self.core.display.isArmed
            let text = """
            Look for the lock icon in the menu bar at the top of the screen.

            Shield: armed. Pull your paired key and the screen locks. Everything you have open keeps running.
            Open lock: not armed. No paired key is plugged in.
            Words next to the icon: something needs your attention. Click the icon to see what.

            \(armed ? "Your key is in and the guard is armed. Try it now: pull the key, then plug it back in and unlock." : "Plug in your paired key and the icon changes to a shield.")

            What the lock screen asks for:
            Key plugged in: it says PIN. That is your YubiKey PIN, the 6 to 8 digits you chose for this key.
            Key not plugged in: it says Password. That is your Mac login password.
            Touch ID works either way. It never asks for your Apple Account password.

            After a restart: with the key plugged in the login box says PIN, and wants your YubiKey PIN. A Mac password typed there uses one of the PIN's three tries. With the key out it says Password. Touch ID does not work for that first login; that is Apple's rule. The guard then starts by itself; look for this icon.

            You can always unlock with Touch ID or your Mac login password, with or without the key.
            """
            let choice = self.ask(title: "Walk-Away Guard is running", text: text, buttons: ["OK", "Check Setup…"])
            if choice != nil {
                self.defaults.set(true, forKey: "welcomeShown")
            } else {
                self.welcomeScheduled = false
            }
            if choice == 1 {
                self.showSetupCheck()
            }
        }
    }

    private func showLockFailedAlert() {
        let time = (lastLockAt ?? Date()).formatted(date: .omitted, time: .shortened)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let text = """
            At \(time) your key was pulled, but over the next 7 seconds this Mac never reported a locked screen.

            If you were away from the Mac, treat it as having been unlocked while you were gone.

            Until this is sorted out, lock with Control-Command-Q before you step away.
            """
            let choice = self.ask(title: "Walk-Away Guard could not confirm the lock", text: text, style: .critical, buttons: ["Check Setup…", "Dismiss"])
            guard choice != nil else { return }
            self.send(.acknowledgeLockFailure)
            if choice == 0 {
                self.showSetupCheck()
            }
        }
    }

    private func showSetupCheck() {
        let ok = "✅", warn = "⚠️", bad = "❌"
        let state = core.display
        let paired = pairedTokenHashes().count
        var lines: [String] = []

        lines.append(core.lockAvailable
            ? "\(ok) This macOS version can lock the screen on request."
            : "\(bad) This macOS version has no usable lock function. The guard cannot lock this Mac.")

        lines.append(paired > 0
            ? "\(ok) A key is paired with your account (\(paired))."
            : "\(bad) No key is paired with your account. Plug in a PIV key and accept the macOS pairing prompt, or run scripts/provision-key.sh.")

        switch state {
        case .armed:
            lines.append("\(ok) Your paired key is plugged in and the guard is armed.")
        case .noKey:
            lines.append("\(warn) No paired key is plugged in, so the guard is not armed right now.")
        default:
            lines.append("\(warn) \(presentation(for: state).headline) \(presentation(for: state).detail)")
        }

        switch screenLockDelayDescription() {
        case "immediate"?:
            lines.append("\(ok) macOS asks for your Mac login password (or YubiKey PIN, or Touch ID) immediately after sleep or screen saver.")
        case let other?:
            lines.append("\(warn) macOS password delay after sleep or screen saver is \"\(other)\", not immediate. Pulling your key still locks, but closing the lid or the screen saver alone may not. Change it in System Settings > Lock Screen.")
        case nil:
            lines.append("\(warn) Could not read the macOS password-after-sleep setting. Check System Settings > Lock Screen.")
        }

        // Only the "off" case is reported. "On" would claim more than this tool can know:
        // macOS has a second switch, in Login Items, that it does not let this tool read.
        if guardStartupSwitch(uid: getuid()) == .off {
            // The remedy is the launchctl command, not the Login Items switch: see
            // launchdEnableCommand for why. The installer and --status say the same.
            lines.append("\(bad) The guard was disabled with launchctl, so it will NOT start the next time you log in or restart. To undo that, run this in Terminal: \(launchdEnableCommand(uid: getuid(), label: guardLaunchLabel))  (This is separate from the Login Items switch, and flipping that switch does not undo it.)")
        }

        if isEnforceSmartCardEnabled() {
            lines.append("\(warn) This Mac is set to require a smart card to log in. Mac login password and Touch ID login are turned off by that policy, not by this guard.")
        }

        lines.append(lastLockLine())
        if !defaults.bool(forKey: "firstLockConfirmed") {
            lines.append("Not tested yet on this Mac: pull your key once to confirm the lock works here.")
        }

        let choice = ask(title: "Walk-Away Guard setup check", text: lines.joined(separator: "\n\n"), buttons: ["OK", "Open Log"])
        if choice == 1 {
            NSWorkspace.shared.open(Log.fileURL)
        }
    }
}
#endif
