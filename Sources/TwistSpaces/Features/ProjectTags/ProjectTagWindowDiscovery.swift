import AppKit
import ApplicationServices

actor ProjectTagWindowDiscovery {
    private struct Candidate {
        let windowID: CGWindowID
        let frame: CGRect
        let projectName: String?
    }

    func currentPairs() async -> [ProjectTagLaunch] {
        guard !Task.isCancelled, AccessibilityPermission.isTrusted else { return [] }
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let windowEntries = entries.filter {
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != getpid()
        }
        let displays = Self.activeDisplays()
        // Eliminate ordinary desktop windows before sending AX requests to their owners.
        let visiblePIDs = Set(windowEntries.compactMap { entry -> pid_t? in
            guard let frame = Self.windowBounds(entry), displays.contains(where: {
                NativeSplitGeometry.coversFullscreenHeight(frame, display: CGDisplayBounds($0))
            }) else { return nil }
            return (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        })
        guard !visiblePIDs.isEmpty, !Task.isCancelled else { return [] }
        let applications = await MainActor.run {
            NSWorkspace.shared.runningApplications.compactMap { app -> ApplicationSnapshot? in
                guard visiblePIDs.contains(app.processIdentifier), app.activationPolicy == .regular,
                      !app.isTerminated else { return nil }
                return ApplicationSnapshot(pid: app.processIdentifier, name: app.localizedName ?? "",
                                           bundleIdentifier: app.bundleIdentifier, bundlePath: app.bundleURL?.path)
            }
        }
        var candidates: [Candidate] = []
        for application in applications {
            guard !Task.isCancelled else { return [] }
            candidates += Self.fullscreenWindows(application, entries: windowEntries)
        }
        return Self.confirmedPairs(candidates, displays: displays)
    }

    private static func fullscreenWindows(_ application: ApplicationSnapshot,
                                          entries: [[String: Any]]) -> [Candidate] {
        let app = AXUIElementCreateApplication(application.pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.2)
        guard let windows = NativeAX.value(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        var usedIDs = Set<CGWindowID>()
        return windows.compactMap { window in
            guard !Task.isCancelled, AXUIElementSetMessagingTimeout(window, 0.2) == .success,
                  NativeAX.string(window, kAXRoleAttribute) == kAXWindowRole,
                  NativeAX.string(window, kAXSubroleAttribute) == kAXStandardWindowSubrole,
                  NativeAX.bool(window, "AXFullScreen"),
                  let frame = NativeAX.frame(window),
                  let windowID = exactWindowID(window, pid: application.pid,
                                               frame: frame, entries: entries),
                  usedIDs.insert(windowID).inserted,
                  let entry = entries.first(where: {
                      ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
                  }), let visibleFrame = windowBounds(entry) else { return nil }
            let title = NativeAX.string(window, kAXTitleAttribute) ?? ""
            return Candidate(windowID: windowID, frame: visibleFrame,
                             projectName: ProjectTagNameResolver.projectName(
                                windowTitle: title, applicationName: application.name,
                                bundleIdentifier: application.bundleIdentifier ?? ""
                             ))
        }
    }

    private static func exactWindowID(_ window: AXUIElement, pid: pid_t, frame: CGRect,
                                      entries: [[String: Any]]) -> CGWindowID? {
        let number = NativeAX.value(window, "AXWindowNumber") as? NSNumber
        return try? NativeWindowIdentity.resolve(number: number?.uint32Value, in: entries, pid: pid, frame: frame)
    }

    func validate(_ launches: [ProjectTagLaunch]) -> (invalid: [ProjectTagLaunch], visible: [ProjectTagLaunch]) {
        guard !launches.isEmpty, !Task.isCancelled,
              let entries = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return ([], []) }
        let displays = Self.activeDisplays()
        var frames: [CGWindowID: CGRect] = [:]
        var visibleIDs = Set<CGWindowID>()
        for entry in entries {
            if let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                frames[id] = Self.windowBounds(entry)
                if (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true {
                    visibleIDs.insert(id)
                }
            }
        }
        let invalid = launches.filter { launch in
            guard displays.contains(launch.displayID), let left = frames[launch.leftWindowID],
                  let right = frames[launch.rightWindowID] else { return true }
            return NativeSplitGeometry.percentage(left: left, right: right,
                                                  display: CGDisplayBounds(launch.displayID)) == nil
        }
        let visible = launches.filter {
            !invalid.contains($0) && visibleIDs.contains($0.leftWindowID) && visibleIDs.contains($0.rightWindowID)
        }
        return (invalid, visible)
    }

    private static func activeDisplays() -> [CGDirectDisplayID] {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }

    private static func confirmedPairs(_ candidates: [Candidate], displays: [CGDirectDisplayID]) -> [ProjectTagLaunch] {
        var results: [ProjectTagLaunch] = []
        var usedIDs = Set<CGWindowID>()
        for displayID in displays {
            let display = CGDisplayBounds(displayID)
            let visible = candidates.filter { NativeSplitGeometry.isOnDisplay($0.frame, display: display) }
            let possible = visible.flatMap { left in
                visible.compactMap { right -> (Candidate, Candidate, Int)? in
                    guard left.windowID != right.windowID,
                          left.frame.minX < right.frame.minX,
                          let percentage = NativeSplitGeometry.percentage(
                            left: left.frame, right: right.frame, display: display
                          ) else { return nil }
                    return (left, right, percentage)
                }
            }.sorted { first, second in
                abs(first.2 - 50) < abs(second.2 - 50)
            }
            for (left, right, _) in possible where !usedIDs.contains(left.windowID) && !usedIDs.contains(right.windowID) {
                if let launch = ProjectTagLaunch(displayID: displayID,
                                                 leftWindowID: left.windowID, rightWindowID: right.windowID,
                                                 leftProjectName: left.projectName,
                                                 rightProjectName: right.projectName) {
                    results.append(launch)
                    usedIDs.insert(left.windowID)
                    usedIDs.insert(right.windowID)
                }
            }
        }
        return results
    }

    private static func windowBounds(_ entry: [String: Any]) -> CGRect? {
        guard let dictionary = entry[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dictionary)
    }
}
