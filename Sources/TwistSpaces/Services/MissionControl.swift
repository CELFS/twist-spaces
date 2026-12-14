import AppKit
import ApplicationServices
import OSLog

// Match system-provided Space labels in list order, including the unnumbered single desktop.
struct DesktopLabels {
    let desktop: String
    let numbered: String
    let actions: [String]

    static func load(from dock: Bundle) -> DesktopLabels {
        DesktopLabels(desktop: dock.localizedString(forKey: "Desktop", value: nil, table: "Localizable"),
                      numbered: dock.localizedString(forKey: "DesktopNum", value: nil, table: "Localizable"),
                      actions: ["AXExitToDesktop", "AXSelectDesktop"].map {
                          dock.localizedString(forKey: $0, value: nil, table: "Accessibility")
                      })
    }

    func firstDesktop(in labels: [String]) -> Int? {
        labels.firstIndex { label in
            let text = label.filter { !$0.isWhitespace }.lowercased()
            let digits = text.filter(\.isNumber)
            var names = [desktop]
            if !digits.isEmpty, numbered.contains("%@") {
                names.append(numbered.replacingOccurrences(of: "%@", with: digits))
            }
            return names.contains { name in
                let forms = [name] + actions.filter { $0.contains("%@") }.map {
                    $0.replacingOccurrences(of: "%@", with: name)
                }
                return forms.contains { $0.filter { !$0.isWhitespace }.lowercased() == text }
            }
        }
    }
}

private struct MissionControl {
    let dock: AXUIElement
    let manager: AXUIElement?
    let labels: DesktopLabels

    init() throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              let url = app.bundleURL, let bundle = Bundle(url: url) else {
            throw NativeSplitError.windowPlacementUnavailable
        }
        labels = .load(from: bundle)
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

    func firstDesktop(in displays: [AXUIElement], target: NativeDisplayTarget, bounds: CGRect) -> AXUIElement? {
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
        var names: [String] = []
        for button in buttons {
            guard NativeAX.string(button, kAXRoleAttribute) == kAXButtonRole else { return nil }
            // The description distinguishes a fullscreen app even if its name resembles a desktop.
            let description = NativeAX.string(button, kAXDescriptionAttribute) ?? ""
            let name = description.isEmpty ? NativeAX.string(button, kAXTitleAttribute) : description
            guard let name, !name.isEmpty else { return nil }
            names.append(name)
        }
        guard let index = labels.firstDesktop(in: names), NativeAX.supportsPress(buttons[index]) else { return nil }
        return buttons[index]
    }
}

extension NewWindowService {
    func selectFirstDesktop(on target: NativeDisplayTarget) async throws {
        enum Phase: String { case opening, display, desktop, press, dismiss }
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
                guard let button = control.firstDesktop(in: displays, target: target, bounds: bounds) else {
                    candidate = nil
                    continue
                }
                guard let previous = candidate, CFEqual(previous.button, button) else {
                    candidate = (button, .now)
                    continue
                }
                guard previous.since.duration(to: .now) >= .milliseconds(300) else { continue }
                try Task.checkCancellation()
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
