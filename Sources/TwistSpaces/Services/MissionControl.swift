import AppKit
import ApplicationServices
import OSLog

private struct MissionControl {
    let dock: AXUIElement
    let manager: AXUIElement?

    init() throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            throw NativeSplitError.windowPlacementUnavailable
        }
        dock = AXUIElementCreateApplication(app.processIdentifier)
        manager = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
            .first.map { AXUIElementCreateApplication($0.processIdentifier) }
        _ = AXUIElementSetMessagingTimeout(dock, 0.3)
        if let manager { _ = AXUIElementSetMessagingTimeout(manager, 0.3) }
    }

    @MainActor
    static func toggle() async throws {
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        guard Bundle(url: url)?.bundleIdentifier == "com.apple.exposelauncher" else {
            throw NativeSplitError.windowPlacementUnavailable
        }
        try await WorkspaceLauncher.openApplication(url)
    }

    private func child(_ identifier: String, of element: AXUIElement) -> AXUIElement? {
        NativeAX.children(element).first { NativeAX.string($0, kAXIdentifierAttribute) == identifier }
    }

    // nil means closed. An empty array means the group exists but is still populating.
    func displays() throws -> [AXUIElement]? {
        guard let children = NativeAX.value(dock, kAXChildrenAttribute) as? [AXUIElement] else {
            throw NewWindowError.readFailed
        }
        let group = children.first { NativeAX.string($0, kAXIdentifierAttribute) == "mc" }
        let displays = group.map(NativeAX.children)?.filter { NativeAX.string($0, kAXIdentifierAttribute) == "mc.display" }
        if let displays, !displays.isEmpty { return displays }
        // Newer systems expose the display groups directly under WindowManager.
        if let manager {
            let direct = NativeAX.children(manager).filter { NativeAX.string($0, kAXIdentifierAttribute) == "mc.display" }
            if !direct.isEmpty { return direct }
        }
        return displays
    }

    func desktopButton(in displays: [AXUIElement], target: NativeDisplayTarget, bounds: CGRect,
                       layout: ManagedDisplaySpaces) -> AXUIElement? {
        let matches = displays.filter { display in
            if let id = NativeAX.value(display, "AXDisplayID") as? NSNumber {
                return id.uint32Value == target.displayID
            }
            guard let frame = NativeAX.frame(display) else { return false }
            return NativeSplitGeometry.approximatelyEqual(frame, bounds)
        }
        guard matches.count == 1, let display = matches.first,
              let spaces = child("mc.spaces", of: display),
              let list = child("mc.spaces.list", of: spaces) else { return nil }
        let buttons = NativeAX.children(list)
        guard let index = layout.buttonIndex(count: buttons.count),
              NativeAX.string(buttons[index], kAXRoleAttribute) == kAXButtonRole,
              NativeAX.supportsPress(buttons[index]) else { return nil }
        return buttons[index]
    }
}

extension NewWindowService {
    func selectFirstDesktop(on target: NativeDisplayTarget, layout: ManagedDisplaySpaces) async throws {
        guard layout.requiresSwitch, try ManagedDisplaySpaces.read(on: target) == layout else {
            throw NativeSplitError.windowPlacementUnavailable
        }
        enum Phase: String { case opening, display, desktop, validate, press, dismiss }
        var phase = Phase.opening
        let control = try MissionControl()
        guard try control.displays() == nil else { throw NativeSplitError.windowPlacementUnavailable }
        try Task.checkCancellation()
        do {
            try await MissionControl.toggle()
            phase = .display
            let observation = WindowObservation(timeout: .seconds(4))
            var candidate: (button: AXUIElement, since: ContinuousClock.Instant)?
            repeat {
                try Task.checkCancellation()
                guard let bounds = target.activeBounds() else { throw NativeSplitError.targetDisplayUnavailable }
                // A failed AX read is not evidence that Mission Control closed.
                let displays: [AXUIElement]?
                do { displays = try control.displays() }
                catch NewWindowError.readFailed { continue }
                guard let displays else {
                    if phase == .dismiss { return }
                    if phase == .desktop { break }
                    continue
                }
                guard phase != .dismiss else { continue }
                phase = .desktop
                guard let button = control.desktopButton(in: displays, target: target, bounds: bounds, layout: layout) else {
                    candidate = nil
                    continue
                }
                guard let previous = candidate, CFEqual(previous.button, button) else {
                    candidate = (button, .now)
                    continue
                }
                guard previous.since.duration(to: .now) >= .milliseconds(300) else { continue }
                try Task.checkCancellation()
                // The user or macOS can reorder Spaces while Mission Control is opening.
                phase = .validate
                guard try layout.matchesButtonOrder(ManagedDisplaySpaces.read(on: target)) else {
                    throw NativeSplitError.windowPlacementUnavailable
                }
                phase = .press
                try NativeAX.press(button)
                phase = .dismiss
            } while try await observation.wait()
            throw NativeSplitError.windowPlacementUnavailable
        } catch {
            Logger(subsystem: "local.twist-spaces", category: "NativeSplit").error("Mission Control failed display=\(target.displayID) phase=\(phase.rawValue, privacy: .public)")
            // Only dismiss a session we opened and can still observe. Never repeat a selection.
            if phase != .opening, (try? control.displays()) != nil { try? await MissionControl.toggle() }
            throw error
        }
    }
}
