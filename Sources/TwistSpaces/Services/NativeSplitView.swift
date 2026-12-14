import AppKit
import ApplicationServices
import OSLog

// Native fullscreen tiling with target-display placement for exact newly created windows only:
// no AX size writes. Private Space queries are confined to desktop preparation.
extension NewWindowService {
    private enum SplitStage {
        case prepare, focusLeft, enterTile, selectPartner(Set<CGWindowID>), confirm, adjust(Pair), verifyRatio

        var label: String {
            switch self {
            case .prepare: "prepare windows"
            case .focusLeft: "focus left"
            case .enterTile: "enter left tile"
            case .selectPartner: "select partner"
            case .confirm: "confirm pair"
            case .adjust: "adjust ratio"
            case .verifyRatio: "verify ratio"
            }
        }
    }

    func applyNativeSplit(left: NativeWindowToken, right: NativeWindowToken, percentage: Int,
                          target: NativeDisplayTarget? = nil,
                          minimumWindowAge: TimeInterval = WindowStabilityPolicy.defaultMinimumAge,
                          progress: WorkspaceLaunchPhaseHandler? = nil) async throws -> NativeSplitResult {
        let started = ContinuousClock.now
        var phase = "identify left"
        defer {
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Split exit phase=\(phase, privacy: .public) elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
            #endif
        }
        guard AccessibilityPermission.isTrusted else { throw NewWindowError.permissionRequired }
        guard !splitInProgress, (10...90).contains(percentage) else { throw NativeSplitError.cancelled }
        splitInProgress = true
        defer { splitInProgress = false }
        let first = try await validatedWindow(left)
        phase = "identify right"
        let second = try await validatedWindow(right)
        guard first.windowID != second.windowID, !CFEqual(first.element, second.element) else { throw NativeSplitError.ambiguousWindow }
        let leftID = first.windowID
        let rightID = second.windowID
        #if DEBUG
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Captured left pid=\(first.application.pid) id=\(leftID) right pid=\(second.application.pid) id=\(rightID) requested=\(percentage)")
        #endif

        let targetBounds = try target.map { target -> CGRect in
            guard target.supportsIndependentSpaces else { throw NativeSplitError.separateSpacesDisabled }
            guard let bounds = target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
            return bounds
        }
        let windows = [first, second]
        let events = WindowEventSource(pids: [first.application.pid, second.application.pid])
        defer { events.stop() }
        var stage = SplitStage.prepare
        var didStartTiling = false
        var pairConfirmed = false
        do {
            while true {
                phase = stage.label
                try Task.checkCancellation()
                if let target, target.activeBounds() != targetBounds { throw NativeSplitError.targetDisplayUnavailable }
                switch stage {
                case .prepare:
                    if let pair = confirmedPair(first, second), target == nil || pair.displayID == target?.displayID {
                        if target != nil {
                            for window in windows where window.origin == .created {
                                try await waitForStableWindow(window, minimumAge: minimumWindowAge)
                            }
                        }
                        await progress?(.creatingSplit)
                        stage = .confirm
                    } else {
                        if let targetBounds {
                            try await prepareForSplit(windows, display: targetBounds,
                                                      minimumWindowAge: minimumWindowAge, progress: progress, phase: &phase)
                        }
                        // Never dismantle an existing fullscreen workspace to reuse one of its windows.
                        for window in windows {
                            phase = "check fullscreen id=\(window.windowID)"
                            if try await fullscreenState(window) { throw NativeSplitError.alreadyFullscreen }
                        }
                        await progress?(.creatingSplit)
                        stage = .focusLeft
                    }
                case .focusLeft:
                    try await focus(first)
                    stage = .enterTile
                case .enterTile:
                    let visible = try await visibleBeforeTiling(windows, display: targetBounds)
                    try await enterLeftTile(first)
                    didStartTiling = true
                    stage = .selectPartner(visible)
                case .selectPartner(let visible):
                    try await selectPartner(second, windowID: rightID, beside: first, leftID: leftID,
                                            visibleBeforeTiling: visible, target: target)
                    stage = .confirm
                case .confirm:
                    let pair = try await waitForPair(first, second, target: target)
                    pairConfirmed = true
                    if abs(pair.percentage - percentage) <= 1 {
                        return nativeSplitResult(pair, leftID: leftID, rightID: rightID)
                    }
                    stage = .adjust(pair)
                case .adjust(let pair):
                    try await dragDivider(pair, percentage: percentage)
                    stage = .verifyRatio
                case .verifyRatio:
                    let pair = try await waitForPair(first, second, target: target, requested: percentage)
                    return nativeSplitResult(pair, leftID: leftID, rightID: rightID)
                }
            }
        } catch {
            if NativeSplitRecovery.requiresRollback(didStartTiling: didStartTiling, pairConfirmed: pairConfirmed),
               confirmedPair(first, second) == nil {
                await rollbackCreatedFullscreenWindows(windows)
            }
            let reason = (error as? NativeSplitError)?.rawValue ?? (error as? NewWindowError)?.rawValue
                ?? (error is CancellationError ? "cancelled" : String(describing: type(of: error)))
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Split failed phase=\(phase, privacy: .public) reason=\(reason, privacy: .public) elapsed=\(String(describing: started.duration(to: .now)), privacy: .public) confirmed=\(pairConfirmed)")
            throw error
        }
    }

    private func waitForPair(_ left: CapturedWindow, _ right: CapturedWindow, target: NativeDisplayTarget?,
                             requested: Int? = nil) async throws -> Pair {
        let observation = WindowObservation(timeout: requested == nil ? .seconds(5) : .seconds(2))
        var samples = StableWindowFrames()
        var stable: Pair?
        repeat {
            try Task.checkCancellation()
            if let target, target.activeBounds() == nil { throw NativeSplitError.targetDisplayUnavailable }
            guard let pair = confirmedPair(left, right), target == nil || pair.displayID == target?.displayID else {
                samples = StableWindowFrames()
                stable = nil
                continue
            }
            guard samples.observe([pair.display, pair.left, pair.right], for: .milliseconds(100)) else {
                stable = nil
                continue
            }
            stable = pair
            if let requested, abs(pair.percentage - requested) > 1 { continue }
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Pair confirmed left=\(left.windowID) right=\(right.windowID) display=\(pair.displayID) actual=\(pair.percentage)")
            #endif
            return pair
        } while try await observation.wait(forEvents: true)
        if let requested, let stable { throw NativeSplitRatioError(requested: requested, actual: stable.percentage) }
        throw NativeSplitError.pairUnconfirmed
    }

    func confirmedNativeSplit(left: NativeWindowToken, right: NativeWindowToken) async throws -> NativeSplitResult? {
        let first = try await validatedWindow(left)
        let second = try await validatedWindow(right)
        guard first.windowID != second.windowID, !CFEqual(first.element, second.element) else { throw NativeSplitError.ambiguousWindow }
        let leftID = first.windowID
        let rightID = second.windowID
        guard let pair = confirmedPair(first, second) else { return nil }
        return nativeSplitResult(pair, leftID: leftID, rightID: rightID)
    }

    private func rollbackCreatedFullscreenWindows(_ windows: [CapturedWindow]) async {
        let candidates = windows.filter {
            NativeSplitRecovery.shouldRestore(origin: $0.origin,
                                              isFullscreen: NativeAX.bool($0.element, "AXFullScreen"))
        }
        guard !candidates.isEmpty else { return }
        #if DEBUG
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Rolling back created fullscreen windows count=\(candidates.count)")
        #endif
        for window in candidates {
            try? setAttribute("AXFullScreen", value: kCFBooleanFalse, on: window.element)
        }
        // Fullscreen transitions are asynchronous. Observe only the flag here: the restored window
        // may land on a desktop Space that is no longer visible on the sole display.
        for _ in 0..<15 {
            if candidates.allSatisfy({ !NativeAX.bool($0.element, "AXFullScreen") }) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func prepareCreatedWindow(_ token: NativeWindowToken, desktop: NativeDesktopSession) async throws {
        guard let window = capturedWindows[token], window.origin == .created else { return }
        let events = WindowEventSource(pids: [window.application.pid])
        defer { events.stop() }
        let current = try await validatedWindow(token)
        try await waitForStableWindow(current, requireWindowed: true, desktop: desktop)
    }

    private func normalizeCreatedWindow(_ window: CapturedWindow) async throws {
        guard window.origin == .created, try await fullscreenState(window) else { return }
        // A window created from an existing fullscreen Space can become fullscreen itself.
        // It may already be hidden after the next app opens, so normalize fullscreen before
        // the visibility-based stability check below.
        guard await isCurrent(window.application),
              windowServerIDs(for: window.application.pid)?.contains(window.windowID) == true else {
            throw NativeSplitError.windowMissing
        }
        try setAttribute("AXFullScreen", value: kCFBooleanFalse, on: window.element)
        try await waitUntilWindowed(window)
    }

    private func prepareForSplit(_ windows: [CapturedWindow], display: CGRect,
                                 minimumWindowAge: TimeInterval,
                                 progress: WorkspaceLaunchPhaseHandler?, phase: inout String) async throws {
        // A new AX window can exist before an Electron or AppKit content tree is ready. Do not
        // take focus or enter fullscreen until its exact WindowServer identity has stayed stable.
        for window in windows where window.origin == .created {
            phase = "stabilize id=\(window.windowID)"
            try await waitForStableWindow(window, requireWindowed: true, minimumAge: minimumWindowAge)
        }
        // Report the phase before the first state-changing AX write.
        await progress?(.arrangingWindows)
        for (index, window) in windows.enumerated() {
            phase = "read placement id=\(window.windowID)"
            let frame = try await placementFrame(window)
            if !NativeSplitGeometry.isOnDisplay(frame, display: display) {
                phase = "place id=\(window.windowID)"
                guard window.origin == .created else { throw NativeSplitError.windowPlacementUnavailable }
                var point = NativeSplitGeometry.placementOrigin(frame, display: display, cascade: index)
                guard let value = AXValueCreate(.cgPoint, &point) else { throw NativeSplitError.windowPlacementUnavailable }
                try setAttribute(kAXPositionAttribute, value: value, on: window.element)
                try await waitForStableWindow(window, display: display, requireWindowed: true)
            } else if window.origin != .created {
                try await waitForStableWindow(window, display: display, requireWindowed: true)
            }
        }
    }

    private func placementFrame(_ window: CapturedWindow) async throws -> CGRect {
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            try Task.checkCancellation()
            guard await isCurrent(window.application) else { throw NativeSplitError.windowMissing }
            guard let ids = windowServerIDs(for: window.application.pid) else { continue }
            guard ids.contains(window.windowID) else { throw NativeSplitError.windowMissing }
            if let frame = NativeAX.frame(window.element), frame.width > 0, frame.height > 0 { return frame }
        } while try await observation.wait(forEvents: true)
        throw NativeSplitError.windowNotReady
    }

    private func visibleBeforeTiling(_ windows: [CapturedWindow], display: CGRect?) async throws -> Set<CGWindowID> {
        // Recheck both identities in one snapshot after focus changes. Separate successful reads
        // on different desktops do not prove the two windows are available together.
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            let entries = windowEntries(onScreen: true)
            guard !entries.isEmpty else { continue }
            if let display {
                guard windows.allSatisfy({ window in
                    guard NativeAX.fullscreen(window.element) == false, let frame = NativeAX.frame(window.element),
                          NativeSplitGeometry.isOnDisplay(frame, display: display) else { return false }
                    return NativeWindowIdentity.isVisible(window.windowID, pid: window.application.pid, in: entries)
                }) else { continue }
            }
            return Set(entries.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
        } while try await observation.wait(forEvents: true)
        throw NativeSplitError.windowPlacementUnavailable
    }

    private func waitUntilWindowed(_ window: CapturedWindow) async throws {
        let observation = WindowObservation(timeout: .seconds(4))
        repeat {
            guard await isCurrent(window.application) else { throw NativeSplitError.windowMissing }
            if NativeAX.fullscreen(window.element) == false { return }
        } while try await observation.wait(forEvents: true)
        throw NativeSplitError.windowNotReady
    }

    private func setAttribute(_ attribute: String, value: CFTypeRef, on window: AXUIElement) throws {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, attribute as CFString, &settable) == .success,
              settable.boolValue else { throw NativeSplitError.windowPlacementUnavailable }
        let result = AXUIElementSetAttributeValue(window, attribute as CFString, value)
        // CannotComplete can mean the application applied the write but did not reply. Observe the
        // exact window instead of retrying a state-changing operation.
        guard result == .success || result == .cannotComplete else { throw NativeSplitError.windowPlacementUnavailable }
    }

    private func waitForStableWindow(_ window: CapturedWindow, display: CGRect? = nil,
                                     requireWindowed: Bool = false, minimumAge: TimeInterval = 0,
                                     desktop: NativeDesktopSession? = nil) async throws {
        let id = window.windowID
        let app = AXUIElementCreateApplication(window.application.pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.5)
        var samples = StableWindowFrames()
        var requestedFocus = false
        var lastVisible = false
        var normalized = false
        let observation = WindowObservation(timeout: .seconds(9), interval: .milliseconds(200))
        repeat {
            try Task.checkCancellation()
            guard await isCurrent(window.application) else { throw NativeSplitError.windowMissing }
            let visible = NativeWindowIdentity.isVisible(id, pid: window.application.pid, in: windowEntries(onScreen: true))
            lastVisible = visible
            let fullscreen = requireWindowed ? NativeAX.fullscreen(window.element) : false
            if fullscreen == true, !normalized, window.origin == .created {
                try await normalizeCreatedWindow(window)
                normalized = true
                samples = StableWindowFrames()
                try await desktop?.ensureActive()
                continue
            }
            guard let frame = NativeAX.frame(window.element), frame.width > 0, frame.height > 0,
                  fullscreen == false, !NativeAX.bool(app, kAXElementBusyAttribute),
                  display.map({ NativeSplitGeometry.isOnDisplay(frame, display: $0) }) ?? true else {
                samples = StableWindowFrames()
                continue
            }
            guard samples.observe([frame], for: .milliseconds(300)),
                  window.capturedAt.duration(to: .now) >= .seconds(minimumAge) else { continue }
            switch WindowStabilityPolicy.visibilityAction(visible: visible, origin: window.origin,
                                                          requireWindowed: requireWindowed, requestedFocus: requestedFocus) {
            case .ready:
                if let desktop, !(await desktop.isActive) {
                    try await desktop.ensureActive()
                    samples = StableWindowFrames()
                    continue
                }
                return
            case .observe:
                continue
            case .focus:
                guard windowServerIDs(for: window.application.pid)?.contains(id) == true else {
                    throw NativeSplitError.windowMissing
                }
                requestedFocus = true
                samples = StableWindowFrames()
                try await focus(window)
            }
        } while try await observation.wait(forEvents: true)
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Window not ready id=\(id) visible=\(lastVisible) requestedFocus=\(requestedFocus) normalized=\(normalized)")
        throw NativeSplitError.windowNotReady
    }

    private func focus(_ window: CapturedWindow) async throws {
        let pid = window.application.pid
        guard await isCurrent(window.application),
              windowServerIDs(for: pid)?.contains(window.windowID) == true else { throw NativeSplitError.windowMissing }
        let app = AXUIElementCreateApplication(window.application.pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.5)
        _ = AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        _ = AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(window.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        _ = await MainActor.run { NSRunningApplication(processIdentifier: pid)?.activate(options: []) }
        _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let observation = WindowObservation(timeout: .seconds(2))
        var attempt = 0
        repeat {
            attempt += 1
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Focus pid=\(pid) attempt=\(attempt) frontmost=\(NativeAX.bool(app, kAXFrontmostAttribute)) focusedMatches=\(NativeAX.element(app, kAXFocusedWindowAttribute).map { CFEqual($0, window.element) } == true)")
            #endif
            // An app can remember a focused window while another app still owns the menu bar.
            if NativeAX.bool(app, kAXFrontmostAttribute),
               let focused = NativeAX.element(app, kAXFocusedWindowAttribute), CFEqual(focused, window.element) { return }
        } while try await observation.wait(forEvents: true)
        throw NativeSplitError.focusFailed
    }

    private func windowMenu(in app: AXUIElement) async throws -> AXUIElement {
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            guard let bar = NativeAX.element(app, kAXMenuBarAttribute) else { continue }
            let menus = NativeAX.children(bar).filter {
                ["Window", "窗口", "視窗"].contains(NativeAX.string($0, kAXTitleAttribute) ?? "")
            }
            guard menus.count <= 1 else { throw NativeSplitError.menuUnavailable }
            if let menu = menus.first { return menu }
        } while try await observation.wait()
        throw NativeSplitError.menuUnavailable
    }

    private func enterLeftTile(_ window: CapturedWindow) async throws {
        var phase = "menu bar"
        defer {
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Tile menu pid=\(window.application.pid) phase=\(phase, privacy: .public)")
            #endif
        }
        let app = AXUIElementCreateApplication(window.application.pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.5)
        let menu = try await windowMenu(in: app)
        try Task.checkCancellation()
        guard NativeAX.bool(app, kAXFrontmostAttribute),
              let focused = NativeAX.element(app, kAXFocusedWindowAttribute), CFEqual(focused, window.element) else {
            throw NativeSplitError.focusFailed
        }
        phase = "press window menu"
        try NativeAX.press(menu)
        var commandSent = false
        defer {
            // Dismiss our own menu on failure; never send a global Escape to another app.
            if !commandSent { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
        }
        var submenuOpened = false
        let observation = WindowObservation(timeout: .seconds(4))
        var attempt = 0
        while try await observation.wait() {
            attempt += 1
            phase = "read commands attempt=\(attempt)"
            // Opening an Electron/native submenu validates and can replace its AX children.
            // Read fresh nodes and match actionable menu items, not identically titled containers.
            let nodes = try NativeAX.menuItems(menu, depth: 5)
            let parents = nodes.filter { NativeSplitMenu.isTileMenu($0.title) }
            phase += " nodes=\(nodes.count) parents=\(parents.count)"
            guard parents.count <= 1 else { throw NativeSplitError.menuUnavailable }
            if !submenuOpened, let parent = parents.first {
                // AXPress executes a menu item; submenu disclosure is a pointer hover.
                // Pressing the parent can dismiss the native menu before its children validate.
                try NativeAX.revealSubmenu(parent.element)
                phase += " submenu revealed"
                submenuOpened = true
                continue
            }
            let candidates = nodes.filter {
                NativeSplitMenu.isLeftCommand($0.title, ancestors: $0.path)
                    && NativeAX.bool($0.element, kAXEnabledAttribute) && NativeAX.supportsPress($0.element)
            }
            phase += " enabledCommands=\(candidates.count)"
            guard candidates.count <= 1 else { throw NativeSplitError.menuUnavailable }
            guard let command = candidates.first else { continue }
            guard NativeAX.bool(app, kAXFrontmostAttribute),
                  let focused = NativeAX.element(app, kAXFocusedWindowAttribute), CFEqual(focused, window.element) else {
                throw NativeSplitError.focusFailed
            }
            try Task.checkCancellation()
            try NativeAX.press(command.element)
            phase = "left tile command sent"
            commandSent = true
            return
        }
        throw NativeSplitError.menuUnavailable
    }

    private func selectPartner(_ window: CapturedWindow, windowID: CGWindowID, beside left: CapturedWindow,
                               leftID: CGWindowID, visibleBeforeTiling: Set<CGWindowID>,
                               target: NativeDisplayTarget?) async throws {
        guard let dockPID = await MainActor.run(body: {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        }) else { throw NativeSplitError.selectionUnavailable }
        var samples = StableWindowFrames()
        #if DEBUG
        var stableBounds: CGRect?
        #endif
        let observation = WindowObservation(timeout: .seconds(5), interval: .milliseconds(125))
        var attempt = 0
        while try await observation.wait(forEvents: true) {
            attempt += 1
            if let target, target.activeBounds() == nil { throw NativeSplitError.targetDisplayUnavailable }
            guard await isCurrent(window.application), await isCurrent(left.application) else { throw NativeSplitError.windowMissing }
            let entries = windowEntries(onScreen: true)
            #if DEBUG
            tracePartnerSelection(entries, leftID: leftID, rightID: windowID, rightPID: window.application.pid,
                                  dockPID: dockPID, previous: stableBounds, attempt: attempt,
                                  visibleBeforeTiling: visibleBeforeTiling)
            #endif
            // On the verified macOS 15.4.1 picker, preview bounds follow the original window IDs.
            // Dock's AX tree need not expose pressable previews; never infer identity from a title.
            guard let first = entries.first(where: {
                      ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == leftID
                          && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == left.application.pid
                  }),
                  let second = entries.first(where: {
                      ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
                          && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == window.application.pid
                  }),
                  let leftBounds = bounds(of: first), let preview = bounds(of: second),
                  let display = displayContaining(leftBounds),
                  target == nil || target?.activeBounds() == display,
                  let point = NativeSplitGeometry.pickerPoint(left: leftBounds, preview: preview, display: display),
                  entries.contains(where: {
                      guard ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == dockPID,
                            let id = ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                            !visibleBeforeTiling.contains(id), let frame = bounds(of: $0) else { return false }
                      // The observed picker backdrop is layer -1; layer 20 may only be a hover label.
                      // Require a newly visible display-sized Dock backdrop, not any fixed layer.
                      return NativeSplitGeometry.isPickerBackdrop(frame, display: display)
                  }) else {
                samples = StableWindowFrames()
                #if DEBUG
                stableBounds = nil
                #endif
                continue
            }
            #if DEBUG
            stableBounds = preview
            #endif
            guard samples.observe([leftBounds, preview], for: .milliseconds(125)) else { continue }
            // Only click once the exact target thumbnail has stopped animating in the native picker.
            try Task.checkCancellation()
            try NativeAX.clickPreview(at: point)
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Partner click sent id=\(windowID) x=\(point.x) y=\(point.y)")
            #endif
            return
        }
        throw NativeSplitError.selectionUnavailable
    }

    #if DEBUG
    func traceMatchedPair(_ left: CapturedWindow, _ right: CapturedWindow) {
        let leftID = left.windowID
        let rightID = right.windowID
        traceMatchedWindow(left, id: leftID)
        traceMatchedWindow(right, id: rightID)
        let percentage = confirmedPair(left, right)?.percentage
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Matched pair verified=\(percentage != nil) actual=\(percentage ?? -1)")
    }

    // Inspect the existing matched windows without changing their layout or asking for screen capture.
    private func traceMatchedWindow(_ window: CapturedWindow, id: CGWindowID?) {
        var raw: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(window.element, "AXFullScreen" as CFString, &raw)
        let fullscreen = (raw as? NSNumber)?.stringValue ?? "unknown"
        let frame = String(describing: NativeAX.frame(window.element))
        let entries = windowEntries(onScreen: false).filter {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == window.application.pid
                && ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
        }.map {
            "id=\($0[kCGWindowNumber as String] ?? "nil") visible=\($0[kCGWindowIsOnscreen as String] ?? "nil") layer=\($0[kCGWindowLayer as String] ?? "nil") bounds=\(String(describing: bounds(of: $0)))"
        }.joined(separator: "; ")
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("Matched pid=\(window.application.pid) fullscreen=\(fullscreen, privacy: .public) axError=\(error.rawValue) axFrame=\(frame, privacy: .public); \(entries, privacy: .public)")
    }

    // Numeric window metadata only: record each gate independently without changing picker behavior.
    // Read with: log show --last 10m --predicate 'subsystem == "local.twist-spaces" AND category == "NativeSplit"'
    private func tracePartnerSelection(_ entries: [[String: Any]], leftID: CGWindowID, rightID: CGWindowID,
                                       rightPID: pid_t, dockPID: pid_t, previous: CGRect?, attempt: Int,
                                       visibleBeforeTiling: Set<CGWindowID>) {
        let first = entries.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == leftID }
        let second = entries.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == rightID }
        let left = first.flatMap { bounds(of: $0) }
        let right = second.flatMap { bounds(of: $0) }
        let display = left.flatMap { displayContaining($0) }
        let point = left.flatMap { left in right.flatMap { right in display.flatMap {
            NativeSplitGeometry.pickerPoint(left: left, preview: right, display: $0)
        } } }
        let dock = entries.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == dockPID }
        var overlay = false
        if let point {
            for entry in dock where (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 20 {
                if bounds(of: entry)?.contains(point) == true { overlay = true }
            }
        }
        var newBackdrop = false
        if let display {
            for entry in dock {
                if let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                   !visibleBeforeTiling.contains(id), let frame = bounds(of: entry),
                   NativeSplitGeometry.isPickerBackdrop(frame, display: display) { newBackdrop = true }
            }
        }
        let windows = ([first, second].compactMap { $0 } + dock).map { entry in
            "id=\(entry[kCGWindowNumber as String] ?? "nil") pid=\(entry[kCGWindowOwnerPID as String] ?? "nil") layer=\(entry[kCGWindowLayer as String] ?? "nil") bounds=\(String(describing: bounds(of: entry)))"
        }.joined(separator: "; ")
        let stable = right.map { rect in previous.map { NativeSplitGeometry.approximatelyEqual($0, rect) } == true } == true
        let gates = "attempt=\(attempt) leftFound=\(first != nil) rightFound=\(second != nil) rightOwner=\((second?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == rightPID) display=\(String(describing: display)) geometry=\(point != nil) newBackdrop=\(newBackdrop) dockLayer20=\(overlay) stable=\(stable)"
        Logger(subsystem: "local.twist-spaces", category: "NativeSplit").notice("\(gates, privacy: .public); \(windows, privacy: .public)")
    }
    #endif

    func bounds(of entry: [String: Any]) -> CGRect? {
        guard let value = entry[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: value)
    }

    private func displayContaining(_ frame: CGRect) -> CGRect? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return nil }
        for id in displays.prefix(Int(count)) {
            let display = CGDisplayBounds(id)
            if display.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                return display
            }
        }
        return nil
    }

    func windowServerIDs(for pid: pid_t) -> Set<CGWindowID>? {
        guard let entries = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        return Set(entries.compactMap {
            guard ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else { return nil }
            return ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }

    func windowID(_ element: AXUIElement, pid: pid_t, excluding: Set<CGWindowID> = []) throws -> CGWindowID {
        let entries = windowEntries(onScreen: false)
        let number = NativeAX.value(element, "AXWindowNumber") as? NSNumber
        return try NativeWindowIdentity.resolve(number: number?.uint32Value, in: entries, pid: pid,
                                                frame: number == nil ? NativeAX.frame(element) : nil,
                                                excluding: excluding)
    }

    func windowEntries(onScreen: Bool) -> [[String: Any]] {
        // Window metadata only; no screen capture and no recording permission request.
        CGWindowListCopyWindowInfo(onScreen ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private struct Pair {
        let left: CGRect
        let right: CGRect
        let display: CGRect
        let displayID: CGDirectDisplayID
        let percentage: Int
    }

    private func nativeSplitResult(_ pair: Pair, leftID: CGWindowID, rightID: CGWindowID) -> NativeSplitResult {
        NativeSplitResult(percentage: pair.percentage, displayID: pair.displayID,
                          leftWindowID: leftID, rightWindowID: rightID)
    }

    private func confirmedPair(_ left: CapturedWindow, _ right: CapturedWindow) -> Pair? {
        guard NativeAX.bool(left.element, "AXFullScreen"), NativeAX.bool(right.element, "AXFullScreen"),
              let first = NativeAX.frame(left.element), let second = NativeAX.frame(right.element) else { return nil }
        let visible = windowEntries(onScreen: true)
        guard [left, right].allSatisfy({
            NativeWindowIdentity.isVisible($0.windowID, pid: $0.application.pid, in: visible)
        }) else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return nil }
        for id in displays.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            if let percentage = NativeSplitGeometry.percentage(left: first, right: second, display: bounds) {
                return Pair(left: first, right: second, display: bounds, displayID: id, percentage: percentage)
            }
        }
        return nil
    }

    private func dragDivider(_ pair: Pair, percentage: Int) async throws {
        // Adjust the already-confirmed native divider, never resize normal desktop windows.
        guard CGPreflightPostEventAccess() else { throw NewWindowError.permissionRequired }
        let gap = pair.right.minX - pair.left.maxX
        let start = CGPoint(x: pair.left.maxX + gap / 2, y: pair.left.midY)
        let end = CGPoint(x: pair.display.minX + (pair.display.width - gap) * CGFloat(percentage) / 100 + gap / 2, y: start.y)
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) else {
            throw NativeSplitError.ratioUnavailable
        }
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else { throw NativeSplitError.cancelled }
        move.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(80))
        try Task.checkCancellation()
        guard let pointer = CGEvent(source: nil)?.location,
              abs(pointer.x - start.x) <= 2, abs(pointer.y - start.y) <= 2,
              !CGEventSource.buttonState(.combinedSessionState, button: .left) else { throw NativeSplitError.cancelled }
        down.post(tap: .cghidEventTap)
        defer { up.post(tap: .cghidEventTap) }
        for step in 1...12 {
            let position = CGPoint(x: start.x + (end.x - start.x) * CGFloat(step) / 12, y: start.y)
            guard let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: position, mouseButton: .left) else {
                throw NativeSplitError.ratioUnavailable
            }
            drag.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
