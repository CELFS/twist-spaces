import CoreGraphics
import Testing
@testable import TwistSpaces

@Test func splitDesktopWaitsForSpaceChangeAndBothOriginalWindowsToLeave() {
    let start = ContinuousClock.now
    var transition = DesktopTransition(switchingFrom: 0)
    func ready(_ ms: Int, _ revision: Int, visible: Bool = false, fullscreen: Bool = false) -> Bool {
        transition.ready(revision: revision, originalVisible: visible, fullscreen: fullscreen,
                         now: start + .milliseconds(ms))
    }
    #expect(!ready(0, 0))
    #expect(!ready(300, 0))
    #expect(!ready(400, 1, visible: true))
    #expect(!ready(600, 1))
    #expect(!ready(800, 1, fullscreen: true))
    #expect(!ready(900, 1))
    #expect(!ready(1100, 2))
    #expect(ready(1300, 2))
}

@Test func ordinaryDesktopDoesNotRequireSpaceChangeOrAppActivation() {
    let start = ContinuousClock.now
    var ordinary = DesktopTransition(switchingFrom: nil)
    let first = ordinary.ready(revision: 0, originalVisible: false, fullscreen: false, now: start)
    let stable = ordinary.ready(revision: 0, originalVisible: false, fullscreen: false, now: start + .milliseconds(200))
    #expect(!first)
    #expect(stable)
}

@Test func firstOrdinaryDesktopFollowsDisplayOrderAndExcludesFullscreenApps() {
    let labels = DesktopLabels(desktop: "Desktop", numbered: "Desktop %@", actions: ["exit to %@", "select %@"])
    #expect(labels.firstDesktop(in: ["exit to full screen Desktop 1", "exit to Desktop 4", "Desktop 2"]) == 1)
    #expect(labels.firstDesktop(in: ["Cursor & Codex", "select Desktop"]) == 1)
    #expect(labels.firstDesktop(in: ["Desktop Manager", "add desktop", "exit to full screen Cursor"]) == nil)
    let chinese = DesktopLabels(desktop: "桌面", numbered: "桌面%@", actions: ["退出到“%@”", "选择“%@”"])
    #expect(chinese.firstDesktop(in: ["退出到全屏幕“桌面1”", "退出到“桌面 3”", "桌面1"]) == 1)
    #expect(chinese.firstDesktop(in: ["桌面2", "桌面1"]) == 0)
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
