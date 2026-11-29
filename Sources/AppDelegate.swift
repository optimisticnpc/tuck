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

    // Auto-hide: once the icons have been showing for this long, hide them
    // again, unless you're using the menu bar right then.
    private let autoHideDelay: TimeInterval = 10
    private var autoHideTimer: Timer?
    // Set when Tuck showed everything because a new icon slid behind the
    // divider and it couldn't move it. Auto-hide then waits for you, because
    // hiding again would tuck the newcomer away and make it part of the
    // hidden set without you choosing that. Clicking the arrow clears it.
    private var waitingForUserAfterNewIcon = false
    private var autoHideEnabled: Bool {
        get { defaults.object(forKey: "autoHide") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoHide") }
    }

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
        slotTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.watchVisibleRow()
        }

        if !defaults.bool(forKey: "hasLaunchedBefore") {
            // First run: stay expanded so the divider is visible, and explain.
            defaults.set(true, forKey: "hasLaunchedBefore")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showHowTo() }
        } else {
            // Ask once for the permission auto-move needs.
            if !AXIsProcessTrusted() && !defaults.bool(forKey: "askedForAccessibility") {
                defaults.set(true, forKey: "askedForAccessibility")
                requestAccessibility()
            }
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
            waitingForUserAfterNewIcon = false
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

        let autoMoveItem = NSMenuItem(
            title: AXIsProcessTrusted()
                ? "Auto-Move New Icons" : "Auto-Move New Icons (needs Accessibility)…",
            action: #selector(menuAutoMove), keyEquivalent: "")
        autoMoveItem.target = self
        autoMoveItem.state = AXIsProcessTrusted() ? .on : .off
        menu.addItem(autoMoveItem)

        let autoHide = NSMenuItem(title: "Hide Again After 10 Seconds",
                                  action: #selector(menuAutoHide), keyEquivalent: "")
        autoHide.target = self
        autoHide.state = autoHideEnabled ? .on : .off
        menu.addItem(autoHide)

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

    @objc private func menuToggle() {
        waitingForUserAfterNewIcon = false
        setCollapsed(!isCollapsed)
    }
    @objc private func menuHowTo() { showHowTo() }
    @objc private func menuAutoHide() {
        autoHideEnabled.toggle()
        if autoHideEnabled && !isCollapsed {
            scheduleAutoHide(after: autoHideDelay)
        } else if !autoHideEnabled {
            autoHideTimer?.invalidate()
            autoHideTimer = nil
        }
    }
    @objc private func menuAutoMove() {
        if AXIsProcessTrusted() {
            showAlert(
                title: "Auto-move is on",
                text: "To turn it off, switch Tuck off in System Settings → Privacy & Security → Accessibility. Tuck will then show new icons instead of moving them.")
        } else {
            requestAccessibility()
        }
    }

    /// Shows macOS's own "allow Tuck to control this computer" prompt.
    private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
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
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        if !collapse && autoHideEnabled && !waitingForUserAfterNewIcon {
            scheduleAutoHide(after: autoHideDelay)
        }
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
                // Something new slid in behind the divider and stayed there.
                if AXIsProcessTrusted() {
                    // Move it back out to the visible side, then hide again.
                    autoMove(count: now - baseline)
                } else {
                    // Without permission to move it, show it rather than hide
                    // it without being asked. Clicking the arrow again
                    // accepts the new set as hidden.
                    log("Un-hid by itself: \(now) icons behind the divider, expected \(baseline) (no Accessibility permission to move it); auto-hide paused until you click the arrow")
                    waitingForUserAfterNewIcon = true
                    applyCollapsed(false)
                }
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
    // MARK: - Auto-hide

    private func scheduleAutoHide(after delay: TimeInterval) {
        autoHideTimer?.invalidate()
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.autoHideIfIdle()
        }
    }

    private func autoHideIfIdle() {
        guard !isCollapsed, !isAutoMoving, autoHideEnabled, !waitingForUserAfterNewIcon else { return }
        // Not while you're in the middle of something: pointer on the menu
        // bar, a mouse button held, or a menu open (e.g. OneDrive's). Check
        // again shortly.
        if pointerIsOnMenuBar() || NSEvent.pressedMouseButtons != 0 || aMenuIsOpen() {
            scheduleAutoHide(after: 3)
            return
        }
        // If the divider is on the wrong side, hiding would trap the arrow.
        // Stay showing quietly; clicking the arrow explains the problem.
        guard dividerIsLeftOfToggle() else { return }
        applyCollapsed(true)
    }

    private func pointerIsOnMenuBar() -> Bool {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
            return screen.frame.contains(pointer)
                && pointer.y >= screen.frame.maxY - max(menuBarHeight, 40)
        }
    }

    private func aMenuIsOpen() -> Bool {
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { ($0[kCGWindowLayer as String] as? Int) == menuLevel }
    }

    // MARK: - Auto-move

    // An icon that an app adds (or re-adds) lands at the far left, behind the
    // divider. Tuck moves it back by doing the same ⌘-drag you would: show
    // everything, drag the newcomer to just right of the divider, hide again.
    // Posting mouse events needs Accessibility permission.

    private var isAutoMoving = false

    // Where to put a re-added icon back. Apps like Outlook remove their icon
    // and add it again; the new copy lands behind the divider. Tuck watches
    // the visible icons right of the arrow, and when one disappears it notes
    // how many icons were to its right. Auto-move then drops the newcomer
    // into that same spot instead of next to the arrow.
    // Each icon is its own window with its own ID, so this works even when
    // two neighbours are the same width.
    private var visibleRowIDs: [CGWindowID]?
    private var vanishedSlot: (iconsToRight: Int, at: Date)?
    private let vanishedSlotLifetime: TimeInterval = 30 * 60
    private var slotTimer: Timer?
    private var lastDropDescription = ""

    private func autoMove(count: Int) {
        guard !isAutoMoving else { return }
        // Don't grab the mouse while you're using it. If you've touched the
        // mouse or keyboard in the last 1.5 s, or a button is held, try again
        // on the next check.
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        guard idle >= 1.5, NSEvent.pressedMouseButtons == 0 else { return }

        isAutoMoving = true
        applyCollapsed(false) // stops the watch timer too
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.moveNextIcon(remaining: count, attemptsLeft: count + 2)
        }
    }

    private func moveNextIcon(remaining: Int, attemptsLeft: Int) {
        if remaining == 0 {
            isAutoMoving = false
            log("Auto-moved a new icon out from behind the divider (\(lastDropDescription))")
            setCollapsed(true)
            return
        }
        guard attemptsLeft > 0, let layout = expandedLayout(),
              let newcomer = layout.behind.min(by: { $0.minX < $1.minX }) else {
            isAutoMoving = false
            waitingForUserAfterNewIcon = true
            autoHideTimer?.invalidate()
            autoHideTimer = nil
            log("Auto-move gave up; left everything showing until you click the arrow")
            return
        }
        let before = layout.behind.count
        let target = dropTarget(in: layout)
        lastDropDescription = target.x == layout.toggle.maxX + 3
            ? "dropped right of the arrow" : "put back where an icon had vanished"
        commandDrag(from: CGPoint(x: newcomer.midX, y: newcomer.midY), to: target)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let moved = (self.expandedLayout()?.behind.count ?? before) < before
            self.moveNextIcon(remaining: moved ? remaining - 1 : remaining,
                              attemptsLeft: attemptsLeft - 1)
        }
    }

    /// Where to drop a newcomer: back in the spot an icon recently vanished
    /// from, if Tuck saw one go; otherwise just right of the arrow, with your
    /// other visible icons rather than in the gap left of the arrow.
    private func dropTarget(in layout: (behind: [CGRect], visible: [CGRect], toggle: CGRect)) -> CGPoint {
        let y = layout.toggle.midY
        defer { vanishedSlot = nil } // one icon per remembered spot
        if let slot = vanishedSlot,
           Date().timeIntervalSince(slot.at) < vanishedSlotLifetime,
           slot.iconsToRight <= layout.visible.count {
            if slot.iconsToRight == 0, let last = layout.visible.last {
                // It was the right-most movable icon: drop on the right part
                // of the current last icon.
                return CGPoint(x: last.maxX - 3, y: y)
            }
            if slot.iconsToRight > 0 {
                // Drop on the left edge of the icon that was its right-hand
                // neighbour, so it lands just left of that icon.
                let neighbour = layout.visible[layout.visible.count - slot.iconsToRight]
                return CGPoint(x: neighbour.minX + 3, y: y)
            }
        }
        return CGPoint(x: layout.toggle.maxX + 3, y: y)
    }

    /// Runs every 2 seconds: notices when a visible icon right of the arrow
    /// disappears altogether, and remembers its spot (see `vanishedSlot`).
    private func watchVisibleRow() {
        guard !isAutoMoving, let toggleFrame = toggle.button?.window?.frame,
              let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let rowTop = primaryHeight - toggleFrame.maxY
        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        var allIDs = Set<CGWindowID>()
        var row: [(id: CGWindowID, x: CGFloat)] = []
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == statusLayer,
                  let id = window[kCGWindowNumber as String] as? CGWindowID else { continue }
            allIDs.insert(id)
            guard let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  abs(rect.minY - rowTop) < 2, rect.width < 1_000,
                  rect.minX >= toggleFrame.maxX - 1 else { continue }
            row.append((id, rect.minX))
        }
        let now = row.sorted { $0.x < $1.x }.map(\.id)
        defer { visibleRowIDs = now }
        guard let previous = visibleRowIDs else { return }
        // Only icons gone from the menu bar entirely. One you ⌘-dragged
        // behind the divider keeps its window, so it doesn't count.
        let gone = previous.enumerated().filter { !allIDs.contains($0.element) }
        guard gone.count == 1, let index = gone.first?.offset else { return }
        let toRight = previous[(index + 1)...].filter { allIDs.contains($0) }.count
        vanishedSlot = (toRight, Date())
        log("An icon vanished from the visible side with \(toRight) icons to its right; a re-added icon goes back there")
    }

    /// With the divider at normal width: the icons left of it, plus the
    /// arrow's frame, in window-list (top-left origin) coordinates, on the
    /// widest display.
    ///
    /// Every display has its own copy of the menu bar. On a narrow one (a
    /// laptop, especially with a notch) the left-most icons don't fit and
    /// are out of sight, so the left-most icon you can see there is not the
    /// newcomer. The widest display is the one most likely to show them all.
    private func expandedLayout() -> (behind: [CGRect], visible: [CGRect], toggle: CGRect)? {
        guard let dividerFrame = divider.button?.window?.frame,
              let toggleFrame = toggle.button?.window?.frame,
              let ownScreen = divider.button?.window?.screen,
              let target = NSScreen.screens.max(by: { $0.frame.width < $1.frame.width }),
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        // Icons sit the same distance from the right edge on every display,
        // so shift Tuck's own frames across to the target display.
        let shift = target.frame.maxX - ownScreen.frame.maxX
        let rowTop = primaryHeight - target.frame.maxY
        func onTarget(_ r: NSRect) -> CGRect {
            CGRect(x: r.minX + shift, y: rowTop, width: r.width, height: r.height)
        }
        let dividerRect = onTarget(dividerFrame)
        let toggleRect = onTarget(toggleFrame)

        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        var behind: [CGRect] = []
        var visible: [CGRect] = []
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == statusLayer,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  abs(rect.minY - rowTop) < 2,
                  rect.width < 1_000 else { continue }
            // Icons right of the arrow, for putting a newcomer back in place.
            if rect.minX >= toggleRect.maxX - 1 {
                visible.append(rect)
                continue
            }
            // A few points of slack: the copies don't line up exactly.
            guard rect.maxX <= dividerRect.minX + 4 else { continue }
            // Only icons you could actually see and click on that display.
            guard rect.minX >= target.frame.minX else { return nil }
            behind.append(rect)
        }
        visible.sort { $0.minX < $1.minX }
        return (behind, visible, toggleRect)
    }

    /// Holds ⌘ and drags with the left button from one point to another,
    /// then puts the pointer back where it was.
    private func commandDrag(from start: CGPoint, to end: CGPoint) {
        let savedPointer = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)

        func postMouse(_ type: CGEventType, at point: CGPoint) {
            let event = CGEvent(mouseEventSource: source, mouseType: type,
                                mouseCursorPosition: point, mouseButton: .left)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
        func postCommandKey(down: Bool) {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: down)
            event?.flags = down ? .maskCommand : []
            event?.post(tap: .cghidEventTap)
            usleep(15_000)
        }

        postCommandKey(down: true)
        postMouse(.mouseMoved, at: start)
        postMouse(.leftMouseDown, at: start)
        let steps = 15
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            postMouse(.leftMouseDragged,
                      at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y))
        }
        postMouse(.leftMouseUp, at: end)
        postCommandKey(down: false)
        if let savedPointer { CGWarpMouseCursorPosition(savedPointer) }
    }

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
