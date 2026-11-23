import AppKit
import ServiceManagement

/// Tuck puts two items in the menu bar:
///
///     [ items you want hidden ]  |  [ other items ]  <
///                              divider            toggle
///
/// Clicking the toggle makes the divider 10,000 points wide. Everything to the
/// divider's left is pushed off the screen. Clicking again shrinks the divider
/// back and the hidden items return. Only public AppKit API is used.
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Status items are laid out right to left in creation order, so the toggle
    // (created first) starts to the right of the divider.
    private let toggle = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let divider = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    private let collapsedDividerLength: CGFloat = 10_000
    private var isCollapsed = false
    private let defaults = UserDefaults.standard

    // Guard against swallowing icons you never chose to hide. macOS puts a
    // newly appearing menu bar icon at the far left, which is behind the
    // divider. When hiding, Tuck counts the icons behind the divider; if that
    // count grows while hidden, it shows everything again so nothing vanishes
    // silently.
    // nil until the first good reading after hiding; that reading becomes
    // the baseline.
    private var hiddenCountWhenTucked: Int?
    private var watchTimer: Timer?
    // How many checks in a row have seen more hidden icons than the baseline.
    // The count must stay high for two checks (about 4 seconds) before Tuck
    // reacts, so brief glitches during animations are ignored.
    private var consecutiveHighReadings = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // autosaveName makes macOS remember where you ⌘-drag each item.
        toggle.autosaveName = "TuckToggle"
        divider.autosaveName = "TuckDivider"

        if let button = toggle.button {
            button.target = self
            button.action = #selector(toggleClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Tuck: click to show or hide. Right-click for options."
        }
        divider.button?.toolTip = "Tuck divider: ⌘-drag icons to the left of this to hide them."

        applyCollapsed(false)

        if !defaults.bool(forKey: "hasLaunchedBefore") {
            // First run: stay expanded so the divider is visible, and explain.
            defaults.set(true, forKey: "hasLaunchedBefore")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showHowTo() }
        } else {
            // Later runs (e.g. at login): tuck away once the bar has laid out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.setCollapsed(true) }
        }
    }

    // MARK: - Clicks

    @objc private func toggleClicked() {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRightClick {
            showMenu()
        } else {
            setCollapsed(!isCollapsed)
        }
    }

    private func showMenu() {
        let menu = NSMenu()

        let showHide = NSMenuItem(
            title: isCollapsed ? "Show Hidden Icons" : "Hide Icons",
            action: #selector(menuToggle), keyEquivalent: "")
        showHide.target = self
        menu.addItem(showHide)
        menu.addItem(.separator())

        let howTo = NSMenuItem(title: "How to Use…", action: #selector(menuHowTo), keyEquivalent: "")
        howTo.target = self
        menu.addItem(howTo)

        let login = NSMenuItem(title: "Open at Login", action: #selector(menuLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Tuck", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        // Attach the menu just long enough to pop it up, so left-click keeps
        // working as a plain toggle afterwards.
        toggle.menu = menu
        toggle.button?.performClick(nil)
        toggle.menu = nil
    }

    @objc private func menuToggle() { setCollapsed(!isCollapsed) }
    @objc private func menuHowTo() { showHowTo() }
    @objc private func menuQuit() {
        // Leave the icons visible if Tuck quits.
        applyCollapsed(false)
        NSApp.terminate(nil)
    }

    @objc private func menuLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showAlert(
                title: "Couldn't change Open at Login",
                text: "\(error.localizedDescription)\n\nYou can add Tuck by hand in System Settings → General → Login Items.")
        }
    }

    // MARK: - Collapse / expand

    private func setCollapsed(_ collapse: Bool) {
        // Safety check: if the divider ended up to the RIGHT of the toggle,
        // widening it would push the toggle off screen too and there would be
        // no way to bring anything back. Refuse and explain instead.
        if collapse && !dividerIsLeftOfToggle() {
            applyCollapsed(false)
            showAlert(
                title: "The divider is on the wrong side",
                text: "Hold ⌘ and drag the thin divider line so it sits to the LEFT of the Tuck arrow, then try again.")
            return
        }
        applyCollapsed(collapse)
    }

    private func applyCollapsed(_ collapse: Bool) {
        isCollapsed = collapse
        watchTimer?.invalidate()
        watchTimer = nil
        consecutiveHighReadings = 0
        hiddenCountWhenTucked = nil
        if collapse {
            // The first reading that sees the widened divider sets the
            // baseline; later readings are compared against it.
            watchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.checkForNewlySwallowedIcons()
            }
        }
        divider.length = collapse ? collapsedDividerLength : NSStatusItem.variableLength
        divider.button?.image = collapse ? nil : Self.dividerImage
        let symbol = collapse ? "chevron.left" : "chevron.right"
        let label = collapse ? "Show hidden icons" : "Hide icons"
        toggle.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }

    private func checkForNewlySwallowedIcons() {
        // Skip readings taken while the divider isn't laid out yet.
        guard isCollapsed, let now = iconsBehindDivider() else { return }
        guard let baseline = hiddenCountWhenTucked else {
            hiddenCountWhenTucked = now
            return
        }
        if now > baseline {
            consecutiveHighReadings += 1
            if consecutiveHighReadings >= 2 {
                log("Un-hid by itself: \(now) icons behind the divider, expected \(baseline)")
                // Something new slid in behind the divider and stayed there.
                // Show it rather than hide it without being asked. Clicking
                // the arrow again accepts the new set as hidden.
                applyCollapsed(false)
            }
        } else {
            consecutiveHighReadings = 0
            if now < baseline {
                // A hidden app quit; lower the baseline so its return isn't
                // treated as a new icon.
                hiddenCountWhenTucked = now
            }
        }
    }

    /// Counts menu bar icon windows that sit entirely left of the divider.
    /// Uses window positions only (no window titles), so it needs no
    /// Screen Recording permission.
    /// Returns nil when the widened divider can't be found on the menu bar
    /// (for example, mid-layout), so no decision is made from a bad reading.
    private func iconsBehindDivider() -> Int? {
        guard let dividerFrame = divider.button?.window?.frame,
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        // Window-list coordinates have their origin at the top-left of the
        // primary display; AppKit's are bottom-left. Convert the divider's top
        // edge so we only count icons on the same display's menu bar (each
        // display has its own copy of every icon).
        let dividerTop = primaryHeight - dividerFrame.maxY
        // .optionAll, not .optionOnScreenOnly: icons pushed off screen are
        // left out of the on-screen list, and those are the ones to count.
        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

        // Collect the menu bar row the divider is on.
        var icons: [(x: CGFloat, width: CGFloat)] = []
        var dividerEdges: [CGFloat] = []
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == statusLayer,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"],
                  abs(y - dividerTop) < 2 else { continue }
            if width >= 1_000 {
                dividerEdges.append(x) // a copy of Tuck's widened divider
            } else {
                icons.append((x, width))
            }
        }

        // While switching desktops or full-screen apps, macOS briefly draws a
        // second copy of the whole menu bar, divider and hidden icons
        // included. Count icons behind any copy of the divider, then divide
        // by the number of copies so a duplicate bar doesn't look like new
        // icons.
        guard let rightmostEdge = dividerEdges.max() else { return nil }
        let hidden = icons.filter { $0.x + $0.width <= rightmostEdge + 1 }.count
        return hidden / dividerEdges.count
    }

    private func dividerIsLeftOfToggle() -> Bool {
        guard let dividerFrame = divider.button?.window?.frame,
              let toggleFrame = toggle.button?.window?.frame else { return false }
        return dividerFrame.maxX <= toggleFrame.minX + 1
    }

    /// A short vertical line, drawn as a template image so it follows the
    /// menu bar's light/dark appearance.
    private static let dividerImage: NSImage = {
        let image = NSImage(size: NSSize(width: 8, height: 16), flipped: false) { rect in
            let line = NSRect(x: rect.midX - 0.75, y: 2, width: 1.5, height: rect.height - 4)
            NSColor.black.setFill()
            NSBezierPath(roundedRect: line, xRadius: 0.75, yRadius: 0.75).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// Appends a timestamped line to ~/Library/Logs/Tuck.log.
    private func log(_ message: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Tuck.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: - Alerts

    private func showHowTo() {
        showAlert(
            title: "How to use Tuck",
            text: """
            1. Find the thin divider line Tuck added to your menu bar, just left of the arrow.
            2. Hold ⌘ (Command) and drag the icons you want hidden (e.g. OneDrive, 1Password) to the LEFT of the divider.
            3. Click the arrow to hide them. Click it again to show them.

            Right-click the arrow for Open at Login and Quit.
            """)
    }

    private func showAlert(title: String, text: String) {
        // An accessory app has to activate itself, or its alert can open
        // behind other windows and ignore clicks.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.window.level = .floating
        alert.runModal()
    }
}
