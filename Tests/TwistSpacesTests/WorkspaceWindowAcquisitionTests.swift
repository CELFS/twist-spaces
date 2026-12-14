import CoreGraphics
import Testing
@testable import TwistSpaces

private func displayEntry(_ identifier: String, current: UInt64, spaces: [(UInt64, Int)]) -> [String: Any] {
    let list: [[String: Any]] = spaces.map { ["ManagedSpaceID": $0.0, "type": $0.1] }
    let active = list.first { $0["ManagedSpaceID"] as? UInt64 == current } ?? [:]
    return ["Display Identifier": identifier, "Current Space": active, "Spaces": list]
}

@Test func desktopTransitionRequiresStableTargetEvenWithoutSpaceNotifications() throws {
    let start = ContinuousClock.now
    let entry = displayEntry("A", current: 425, spaces: [(1, 0), (425, 4), (401, 4), (27, 4), (17, 4)])
    let layout = try #require(ManagedDisplaySpaces(entries: [entry], identifier: "A", isMain: true))
    #expect(layout.destinationID == 1)
    #expect(layout.buttonIndex(count: 5) == 0)
    #expect(layout.buttonIndex(count: 4) == nil)
    var transition = DesktopTransition(destinationID: layout.destinationID, afterMissionControl: true)
    func ready(_ ms: Int, _ current: ManagedDisplaySpaces.Space?, revision: Int = 0) -> Bool {
        transition.ready(current: current, revision: revision, now: start + .milliseconds(ms))
    }
    let target = layout.spaces[0]
    #expect(!ready(0, target))
    #expect(!ready(200, target))
    #expect(!ready(240, layout.current))
    #expect(!ready(300, target))
    #expect(ready(800, target))
    #expect(!ready(900, nil))
    #expect(!ready(1000, target))
    #expect(!ready(1500, target, revision: 1))
    #expect(!ready(2000, ManagedDisplaySpaces.Space(["ManagedSpaceID": UInt64(2), "type": 0]), revision: 1))
    #expect(!ready(2100, target, revision: 1))
    #expect(ready(2600, target, revision: 1))
}

@Test func desktopSelectionUsesTargetDisplayOrderAndKeepsActiveDesktop() throws {
    let other = displayEntry("A", current: 1, spaces: [(1, 0)])
    let list: [(UInt64, Int)] = [(90, 4), (54, 0), (3, 0)]
    func layout(_ id: UInt64, _ spaces: [(UInt64, Int)]) -> ManagedDisplaySpaces? {
        let entry = displayEntry("B", current: id, spaces: spaces)
        return ManagedDisplaySpaces(entries: [other, entry], identifier: "B", isMain: false)
    }
    let split = try #require(layout(90, list))
    #expect(split.destinationID == 54)
    #expect(split.buttonIndex(count: 3) == 1)
    let reordered = try #require(layout(90, [(90, 4), (3, 0), (54, 0)]))
    #expect(!split.matchesButtonOrder(reordered))
    let ordinary = try #require(layout(3, list))
    #expect(split.matchesButtonOrder(ordinary))
    #expect(ordinary.destinationID == 3)
    #expect(!ordinary.requiresSwitch)
    #expect(ordinary.buttonIndex(count: 3) == nil)
}

@Test func desktopSelectionRejectsAmbiguousOrIncompleteSpaceLists() {
    let entry = displayEntry("A", current: 3, spaces: [(3, 0)])
    #expect(ManagedDisplaySpaces(entries: [entry, entry], identifier: "A", isMain: true) == nil)
    #expect(ManagedDisplaySpaces(entries: [entry], identifier: "B", isMain: false) == nil)
    for list: [(UInt64, Int)] in [[(3, 4)], [(3, 4), (3, 0)], [(3, 4), (8, 99), (2, 0)], [(2, 0)]] {
        let invalid = displayEntry("A", current: 3, spaces: list)
        #expect(ManagedDisplaySpaces(entries: [invalid], identifier: "A", isMain: true) == nil)
    }
}

@Test @MainActor func supportedWindowCreationRemainsPreferred() async throws {
    var matched = false
    let token = try await WorkspaceWindowAcquisition.acquire(action: .newWindows, isRunning: true, create: {
        NativeWindowToken(value: 1)
    }, openAndMatch: {
        matched = true
        return NativeWindowToken(value: 2)
    })
    #expect(token.value == 1)
    #expect(!matched)
}

@Test(arguments: [NewWindowError.unsupported, .disabled])
@MainActor func unavailableCreationOpensAndMatchesInstead(_ error: NewWindowError) async throws {
    var opens = 0
    let token = try await WorkspaceWindowAcquisition.acquire(action: .newWindows, isRunning: true, create: {
        throw error
    }, openAndMatch: {
        opens += 1
        return NativeWindowToken(value: 2)
    })
    #expect(token.value == 2)
    #expect(opens == 1)
}

@Test(arguments: [NewWindowError.permissionRequired, .unavailable, .ambiguous, .readFailed, .unconfirmed])
@MainActor func uncertainCreationNeverGuessesAnExistingWindow(_ error: NewWindowError) async {
    var opens = 0
    await #expect(throws: error) {
        try await WorkspaceWindowAcquisition.acquire(action: .newWindows, isRunning: true, create: {
            throw error
        }, openAndMatch: {
            opens += 1
            return NativeWindowToken(value: 2)
        })
    }
    #expect(opens == 0)
}

@Test @MainActor func stoppedAppsAndActivateUseSystemOpeningWithoutCreation() async throws {
    for (action, running) in [(WorkspaceOpenAction.newWindows, false), (.activate, true), (.activate, false)] {
        var creates = 0
        var opens = 0
        let token = try await WorkspaceWindowAcquisition.acquire(action: action, isRunning: running, create: {
            creates += 1
            return NativeWindowToken(value: 1)
        }, openAndMatch: {
            opens += 1
            return NativeWindowToken(value: 2)
        })
        #expect(token.value == 2)
        #expect(creates == 0)
        #expect(opens == 1)
    }
}

@Test @MainActor func fullscreenMatchesAreSuccessfulWithoutClaimingSplitApplied() {
    let matches = [MatchedWindow(applicationName: "Typora", title: "Notes", isFullscreen: false),
                   MatchedWindow(applicationName: "Sourcetree", title: "Sourcetree", isFullscreen: true)]
    let result = NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.matched, .matched])
    #expect(result == .windowsMatched(matches, .preserved))
    #expect(result?.succeeded == true)
    #expect(result?.hasMatchedWindows == true)
    #expect(result?.message.contains("Typora") == true)
    #expect(result?.message.contains("Notes") == true)
    #expect(result?.message.contains("Sourcetree") == true)
    #expect(result != .splitApplied(50))
    #expect(NativeWorkspaceOpening.preservedLayoutResult(Array(matches.suffix(1)), origins: [.matched]) == nil)
}

@Test @MainActor func ordinaryWindowsStillRequireNativePairing() {
    let matches = [MatchedWindow(applicationName: "Left", title: "", isFullscreen: false),
                   MatchedWindow(applicationName: "Right", title: "", isFullscreen: false)]
    #expect(NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.matched, .matched]) == nil)
    let result = WorkspaceLaunchResult.windowsMatched(matches, .failed("test-layout-error"))
    #expect(!result.succeeded)
    #expect(result.hasMatchedWindows)
    #expect(result.message.contains("Left"))
    #expect(result.message.contains("Right"))
    #expect(result.message.contains("test-layout-error"))
}

@Test @MainActor func fullscreenCreatedByThisRequestIsNotPreserved() {
    let matches = [MatchedWindow(applicationName: "Left", title: "", isFullscreen: true),
                   MatchedWindow(applicationName: "Right", title: "", isFullscreen: true)]
    #expect(NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.created, .created]) == nil)
    #expect(NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.created, .matched]) != nil)
}

@Test @MainActor func singleDisplayFullscreenLaunchRemainsAvailableForNormalization() throws {
    let target = NativeDisplayTarget(displayID: CGMainDisplayID(), supportsIndependentSpaces: true)
    #expect(try NativeWorkspaceOpening.validateNewWindowTarget(target) == target)
    let matches = [MatchedWindow(applicationName: "Left", title: "", isFullscreen: true),
                   MatchedWindow(applicationName: "Right", title: "", isFullscreen: false)]
    #expect(NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.created, .matched]) == nil)
    #expect(NativeWorkspaceOpening.preservedLayoutResult(matches, origins: [.matched, .created]) != nil)
}
