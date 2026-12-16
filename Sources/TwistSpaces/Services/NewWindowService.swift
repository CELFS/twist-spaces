import AppKit
import ApplicationServices
import OSLog

enum NewWindowError: String, LocalizedError {
    case permissionRequired, unavailable, unsupported, ambiguous, disabled, readFailed, unconfirmed
    var errorDescription: String? { L10n.text("launch.newError.\(rawValue)") }
}

enum NewWindowCommand {
    static func isStandardWindow(role: String?, subrole: String?) -> Bool {
        role == kAXWindowRole && subrole == kAXStandardWindowSubrole
    }

    static func matches(_ title: String) -> Bool {
        // External menu titles, not UI copy. Never guess from Cmd-N: it may create a file or thread.
        ["new window", "new empty window", "新建窗口", "新窗口", "新建空窗口"]
            .contains(title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

enum NativeWindowOrigin: Equatable, Sendable {
    case created, matched
}

// AX messaging stays off the UI actor, with bounded reads and exactly one action per request.
actor NewWindowService {
    static let shared = NewWindowService()
    private let inspector = WindowInspector()
    struct CapturedWindow {
        let application: ApplicationSnapshot
        let element: AXUIElement
        let origin: NativeWindowOrigin
        let capturedAt: ContinuousClock.Instant
        let windowID: CGWindowID
    }
    var capturedWindows: [NativeWindowToken: CapturedWindow] = [:]
    private var nextWindowToken = 1
    var splitInProgress = false

    func createWindow(in application: ApplicationSnapshot, desktop: NativeDesktopSession) async throws {
        let token = try await createWindowToken(in: application, desktop: desktop)
        defer { release([token]) }
        try await prepareCreatedWindow(token, desktop: desktop)
    }

    func createWindowToken(in application: ApplicationSnapshot,
                           desktop: NativeDesktopSession? = nil) async throws -> NativeWindowToken {
        var phase = "permission"
        defer {
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("Create pid=\(application.pid) phase=\(phase, privacy: .public)")
            #endif
        }
        guard AccessibilityPermission.isTrusted else { throw NewWindowError.permissionRequired }
        let app = try await prepareApplication(application)
        let events = WindowEventSource(pids: [application.pid])
        defer { events.stop() }
        phase = "prepare command"
        let activate = try await shouldActivate(application, app: app, desktop: desktop)
        try await NewWindowExecution.prepare(isCurrent: {
            await self.isCurrent(application)
        }, activate: {
            guard activate else { return false }
            return await MainActor.run {
                NSRunningApplication(processIdentifier: application.pid)?.activate(options: []) ?? false
            }
        })
        if activate, desktop != nil {
            let observation = WindowObservation(timeout: .seconds(2), interval: .milliseconds(200))
            while !NativeAX.bool(app, kAXFrontmostAttribute) {
                guard try await observation.wait(forEvents: true) else { throw NativeSplitError.focusFailed }
            }
        }
        try await desktop?.ensureActive()
        // Activation can rebuild an Electron menu. Resolve the command after the desktop settles.
        phase = "menu"
        let command = try await newWindowItem(in: app)
        // Snapshot before our single command: old windows may have identical frames, even off screen.
        var before = try await initialWindows(of: app)
        if let focused = NativeAX.element(app, kAXFocusedWindowAttribute),
           !before.contains(where: { CFEqual($0, focused) }) { before.append(focused) }
        guard await isCurrent(application) else { throw NewWindowError.unavailable }
        if let desktop, !(await desktop.isActive) { throw NativeSplitError.windowPlacementUnavailable }
        guard let beforeWindowIDs = windowServerIDs(for: application.pid) else { throw NewWindowError.readFailed }
        try Task.checkCancellation()
        let result = AXUIElementPerformAction(command, kAXPressAction as CFString)
        phase = "command result=\(result.rawValue)"
        // CannotComplete can mean the target handled the action but did not reply in time. Never retry it.
        guard result == .success || result == .cannotComplete else { throw NewWindowError.unconfirmed }
        let observation = WindowObservation(timeout: .seconds(5), interval: .milliseconds(250))
        repeat {
            guard await isCurrent(application) else { throw NewWindowError.unavailable }
            let listed = (try? windows(of: app)) ?? []
            var candidates = listed.filter { candidate in !before.contains(where: { CFEqual($0, candidate) }) }
            // Some apps expose their focused document before listing it in AXWindows.
            // Accept it only when it maps to one window created by this exact request.
            if let focused = NativeAX.element(app, kAXFocusedWindowAttribute),
               !before.contains(where: { CFEqual($0, focused) }),
               !candidates.contains(where: { CFEqual($0, focused) }),
               NewWindowCommand.isStandardWindow(role: NativeAX.string(focused, kAXRoleAttribute),
                                                  subrole: NativeAX.string(focused, kAXSubroleAttribute)) {
                candidates.append(focused)
            }
            // AX and WindowServer publish a new window asynchronously. Preserve the creation
            // snapshot even if its geometry is not ready yet; never issue another command.
            let entries = windowEntries(onScreen: false).filter {
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == application.pid
            }
            let newIDs = Set(entries.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
                .subtracting(beforeWindowIDs)
            phase = "observe result=\(result.rawValue) foreground=\(activate) beforeAX=\(before.count) listed=\(listed.count) newAX=\(candidates.count) newCG=\(newIDs.count)"
            guard candidates.count <= 1 else { throw NativeSplitError.ambiguousWindow }
            guard let window = candidates.first, !newIDs.isEmpty else { continue }
            _ = AXUIElementSetMessagingTimeout(window, 0.5)
            let number = NativeAX.value(window, "AXWindowNumber") as? NSNumber
            guard let id = try? NativeWindowIdentity.resolve(number: number?.uint32Value, in: entries,
                                                             pid: application.pid, frame: number == nil ? NativeAX.frame(window) : nil,
                                                             excluding: beforeWindowIDs) else { continue }
            phase = "created id=\(id) foreground=\(activate)"
            return capture(window, application: application, windowID: id)
        } while try await observation.wait(forEvents: true)
        throw NewWindowError.unconfirmed
    }

    private func shouldActivate(_ application: ApplicationSnapshot, app: AXUIElement,
                                desktop: NativeDesktopSession?) async throws -> Bool {
        guard let desktop else { return true }
        try await desktop.ensureActive()
        let focused = NativeAX.element(app, kAXFocusedWindowAttribute)
        guard let display = desktop.target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
        let hasVisibleWindow = windowEntries(onScreen: true).contains { entry in
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == application.pid,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let frame = bounds(of: entry) else { return false }
            return NativeSplitGeometry.isOnDisplay(frame, display: display)
        }
        // Activating an app focused in another Space can take us straight back into its old split.
        // In that case invoke its validated AX menu directly from the prepared desktop.
        return NewWindowExecution.shouldActivate(hasVisibleWindow: hasVisibleWindow,
                                                 focusedFullscreen: focused.flatMap(NativeAX.fullscreen))
    }

    func isCurrent(_ application: ApplicationSnapshot) async -> Bool {
        await MainActor.run {
            guard let running = NSRunningApplication(processIdentifier: application.pid) else { return false }
            return !running.isTerminated && running.bundleIdentifier == application.bundleIdentifier
                && running.bundleURL?.path == application.bundlePath
        }
    }

    private func capture(_ window: AXUIElement, application: ApplicationSnapshot, windowID: CGWindowID,
                         origin: NativeWindowOrigin = .created) -> NativeWindowToken {
        let token = NativeWindowToken(value: nextWindowToken)
        nextWindowToken += 1
        capturedWindows[token] = CapturedWindow(application: application, element: window, origin: origin,
                                               capturedAt: .now, windowID: windowID)
        return token
    }

    func captureFocusedWindow(in application: ApplicationSnapshot, requireSingle: Bool) async throws -> NativeWindowToken {
        let started = ContinuousClock.now
        var phase = "inspect"
        defer {
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("Capture pid=\(application.pid) phase=\(phase, privacy: .public) elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
            #endif
        }
        guard AccessibilityPermission.isTrusted else { throw NewWindowError.permissionRequired }
        let events = WindowEventSource(pids: [application.pid])
        defer { events.stop() }
        let app = try await prepareApplication(application)
        let observation = WindowObservation(timeout: .seconds(4), interval: .milliseconds(200))
        var attempt = 0
        var lastError: any Error = NativeSplitError.windowMissing
        var previous: AXUIElement?
        repeat {
            try Task.checkCancellation()
            attempt += 1
            phase = "read attempt=\(attempt)"
            guard await isCurrent(application) else { throw NativeSplitError.windowMissing }
            guard let current = try? windows(of: app) else {
                previous = nil
                lastError = NewWindowError.readFailed
                continue
            }
            phase = "observe attempt=\(attempt) count=\(current.count)"
            #if DEBUG
            let focused = NativeAX.element(app, kAXFocusedWindowAttribute)
            let cgCount = windowServerIDs(for: application.pid)?.count ?? -1
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("Capture sample pid=\(application.pid) attempt=\(attempt) standardWindows=\(current.count) cgWindows=\(cgCount) focused=\(focused != nil) focusedRole=\(focused.flatMap { NativeAX.string($0, kAXRoleAttribute) } ?? "nil", privacy: .public) focusedSubrole=\(focused.flatMap { NativeAX.string($0, kAXSubroleAttribute) } ?? "nil", privacy: .public)")
            #endif
            if requireSingle, current.count > 1 { throw NativeSplitError.ambiguousWindow }
            let selected: AXUIElement
            if !requireSingle, let focused = NativeAX.element(app, kAXFocusedWindowAttribute),
               current.contains(where: { CFEqual($0, focused) }) {
                selected = focused
                phase += " selected=focused"
            } else if current.count == 1 {
                selected = current[0]
                phase += " selected=single"
            } else {
                previous = nil
                lastError = current.isEmpty ? NativeSplitError.windowMissing : NativeSplitError.ambiguousWindow
                continue
            }
            // Bind before activating the next application, while this window still has focus.
            lastError = NativeSplitError.windowNotReady
            defer { previous = selected }
            guard let previous, CFEqual(previous, selected) else { continue }
            do {
                let id = try windowID(selected, pid: application.pid)
                return capture(selected, application: application, windowID: id, origin: .matched)
            } catch { lastError = error }
        } while try await observation.wait(forEvents: true)
        throw lastError
    }

    private func prepareApplication(_ application: ApplicationSnapshot) async throws -> AXUIElement {
        try Task.checkCancellation()
        guard await isCurrent(application) else { throw NewWindowError.unavailable }
        let app = AXUIElementCreateApplication(application.pid)
        guard AXUIElementSetMessagingTimeout(app, 0.5) == .success else { throw NewWindowError.readFailed }
        // Reuse the existing bounded Cursor compatibility recovery, without another permission prompt.
        if CursorAccessibility.supports(application) {
            let raw = try await initialWindows(of: app)
            if raw.isEmpty { await inspector.prepareEmptyCursor(application) }
        }
        return app
    }

    private func initialWindows(of app: AXUIElement) async throws -> [AXUIElement] {
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            if let windows = try? windows(of: app, standardOnly: false) { return windows }
        } while try await observation.wait()
        throw NewWindowError.readFailed
    }

    func release(_ tokens: [NativeWindowToken]) { for token in tokens { capturedWindows[token] = nil } }

    func windowOrigins(_ tokens: [NativeWindowToken]) throws -> [NativeWindowOrigin] {
        try tokens.map {
            guard let window = capturedWindows[$0] else { throw NativeSplitError.windowMissing }
            return window.origin
        }
    }

    func matchedWindows(_ tokens: [NativeWindowToken]) async throws -> [MatchedWindow] {
        var elements: [AXUIElement] = []
        var ids = Set<CGWindowID>()
        var matches: [MatchedWindow] = []
        for token in tokens {
            let window = try await validatedWindow(token)
            guard ids.insert(window.windowID).inserted, !elements.contains(where: { CFEqual($0, window.element) }) else {
                throw NativeSplitError.ambiguousWindow
            }
            elements.append(window.element)
            matches.append(MatchedWindow(applicationName: window.application.name,
                                         title: NativeAX.string(window.element, kAXTitleAttribute) ?? "",
                                         isFullscreen: try await fullscreenState(window)))
        }
        #if DEBUG
        if tokens.count == 2, let left = capturedWindows[tokens[0]], let right = capturedWindows[tokens[1]] {
            traceMatchedPair(left, right)
        }
        #endif
        return matches
    }

    func fullscreenState(_ window: CapturedWindow) async throws -> Bool {
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            if let fullscreen = NativeAX.fullscreen(window.element) { return fullscreen }
            guard await isCurrent(window.application) else { throw NativeSplitError.windowMissing }
        } while try await observation.wait()
        throw NewWindowError.readFailed
    }

    func validatedWindow(_ token: NativeWindowToken) async throws -> CapturedWindow {
        guard let captured = capturedWindows[token], await isCurrent(captured.application) else { throw NativeSplitError.windowMissing }
        let app = AXUIElementCreateApplication(captured.application.pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.5)
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            try Task.checkCancellation()
            // Identity was bound while creating this exact AX window, before another app took focus.
            if windowServerIDs(for: captured.application.pid)?.contains(captured.windowID) == true,
               let current = try? windows(of: app, standardOnly: false) {
                if current.contains(where: { CFEqual($0, captured.element) }) { return captured }
                if let focused = NativeAX.element(app, kAXFocusedWindowAttribute),
                   CFEqual(focused, captured.element) { return captured }
            }
            guard await isCurrent(captured.application) else { throw NativeSplitError.windowMissing }
        } while try await observation.wait()
        throw NativeSplitError.windowMissing
    }

    private func windows(of app: AXUIElement, standardOnly: Bool = true) throws -> [AXUIElement] {
        var raw: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard result == .success, let windows = raw as? [AXUIElement] else {
            #if DEBUG
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("AXWindows read failed code=\(result.rawValue) hasValue=\(raw != nil)")
            #endif
            throw NewWindowError.readFailed
        }
        guard standardOnly else { return windows }
        let standard = windows.filter {
            _ = AXUIElementSetMessagingTimeout($0, 0.5)
            return NewWindowCommand.isStandardWindow(role: NativeAX.string($0, kAXRoleAttribute), subrole: NativeAX.string($0, kAXSubroleAttribute))
        }
        #if DEBUG
        if standard.isEmpty {
            let roles = windows.map { "\(NativeAX.string($0, kAXRoleAttribute) ?? "nil")/\(NativeAX.string($0, kAXSubroleAttribute) ?? "nil")" }.joined(separator: ",")
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("AXWindows empty standard list rawCount=\(windows.count) roles=\(roles, privacy: .public)")
        }
        #endif
        return standard
    }

    private func newWindowItem(in app: AXUIElement) async throws -> AXUIElement {
        let observation = WindowObservation(timeout: .seconds(3))
        repeat {
            try Task.checkCancellation()
            do { return try readNewWindowItem(in: app) }
            catch NewWindowError.readFailed { continue }
        } while try await observation.wait()
        throw NewWindowError.readFailed
    }

    private func readNewWindowItem(in app: AXUIElement) throws -> AXUIElement {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &raw)
        if status == .cannotComplete || status == .noValue { throw NewWindowError.readFailed }
        guard status == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw NewWindowError.unsupported }
        // CF type identity was checked before this bridged cast.
        var queue: [(AXUIElement, Int)] = [(raw as! AXUIElement, 0)]
        var candidates: [AXUIElement] = []
        var index = 0
        let deadline = ContinuousClock.now + .seconds(3)
        while index < queue.count && index < 400 && ContinuousClock.now < deadline {
            let (element, depth) = queue[index]
            index += 1
            try Task.checkCancellation()
            _ = AXUIElementSetMessagingTimeout(element, 0.5)
            if try menuString(kAXRoleAttribute, of: element) == kAXMenuItemRole,
               let title = try menuString(kAXTitleAttribute, of: element), NewWindowCommand.matches(title) {
                candidates.append(element)
            }
            // Only top-level menu commands qualify; do not descend into profiles or recent documents.
            if depth < 3 {
                var children: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
                if status == .cannotComplete || status == .invalidUIElement { throw NewWindowError.readFailed }
                if status == .success, let children = children as? [AXUIElement] {
                    guard queue.count + children.count <= 400 else { throw NewWindowError.readFailed }
                    queue += children.map { ($0, depth + 1) }
                }
            }
        }
        #if DEBUG
        Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("Menu visited=\(index) queued=\(queue.count) candidates=\(candidates.count)")
        #endif
        guard index == queue.count else { throw NewWindowError.readFailed }
        guard candidates.count <= 1 else { throw NewWindowError.ambiguous }
        guard let command = candidates.first else { throw NewWindowError.unsupported }
        var enabled: CFTypeRef?
        guard AXUIElementCopyAttributeValue(command, kAXEnabledAttribute as CFString, &enabled) == .success,
              let isEnabled = (enabled as? NSNumber)?.boolValue else { throw NewWindowError.readFailed }
        guard isEnabled else { throw NewWindowError.disabled }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(command, &actions) == .success else { throw NewWindowError.readFailed }
        guard (actions as? [String])?.contains(kAXPressAction) == true else { throw NewWindowError.unsupported }
        return command
    }

    private func menuString(_ attribute: String, of element: AXUIElement) throws -> String? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        if status == .cannotComplete || status == .invalidUIElement { throw NewWindowError.readFailed }
        return raw as? String
    }
}
