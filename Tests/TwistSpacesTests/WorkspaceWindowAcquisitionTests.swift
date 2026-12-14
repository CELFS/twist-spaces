import CoreGraphics
import Testing
@testable import TwistSpaces

@Test func splitDesktopWaitsForActivationAndBothOriginalWindowsToLeave() {
    let start = ContinuousClock.now
    var transition = DesktopTransition()
    func step(_ ms: Int, active: Bool, onDesktop: Bool, originalVisible: Bool, revision: Int) -> DesktopTransition.Action {
        transition.next(appActive: active, onTargetDesktop: onDesktop, originalVisible: originalVisible,
                        revision: revision, now: start + .milliseconds(ms))
    }
    #expect(step(0, active: false, onDesktop: false, originalVisible: true, revision: 0) == .activate)
    #expect(step(50, active: false, onDesktop: false, originalVisible: true, revision: 0) == .wait)
    #expect(step(100, active: true, onDesktop: false, originalVisible: true, revision: 0) == .selectWindow)
    #expect(step(200, active: true, onDesktop: true, originalVisible: true, revision: 1) == .wait)
    #expect(step(300, active: true, onDesktop: true, originalVisible: false, revision: 1) == .wait)
    #expect(step(400, active: true, onDesktop: true, originalVisible: false, revision: 2) == .wait)
    #expect(step(500, active: true, onDesktop: true, originalVisible: false, revision: 2) == .ready)
}

@Test func ordinaryDesktopDoesNotTakeFocusAndUnchangedSplitCannotReportSuccess() {
    let start = ContinuousClock.now
    var ordinary = DesktopTransition()
    var split = DesktopTransition()
    let first = ordinary.next(appActive: false, onTargetDesktop: true, originalVisible: false, revision: 0, now: start)
    let ready = ordinary.next(appActive: false, onTargetDesktop: true, originalVisible: false, revision: 0,
                              now: start + .milliseconds(100))
    #expect(first == .wait)
    #expect(ready == .ready)
    for seconds in 0...5 {
        let result = split.next(appActive: true, onTargetDesktop: false, originalVisible: true,
                                revision: 0, now: start + .seconds(seconds))
        #expect(result == (seconds == 0 ? .selectWindow : .wait))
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
