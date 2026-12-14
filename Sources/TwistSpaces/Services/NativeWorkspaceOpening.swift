import AppKit
import OSLog

@MainActor
enum NativeWorkspaceOpening {
    static func open(_ workspace: Workspace, urls: [String: URL], action: WorkspaceOpenAction,
                     target: NativeDisplayTarget?, minimumWindowAge: TimeInterval,
                     progress: WorkspaceLaunchProgressHandler?,
                     projectTag: ProjectTagLaunchHandler?) async throws -> WorkspaceLaunchResult {
        guard AccessibilityPermission.isTrusted else { throw NewWindowError.permissionRequired }
        var desktop: NativeDesktopSession?
        defer { desktop?.close() }
        if action == .newWindows {
            let target = try validateNewWindowTarget(target)
            desktop = try NativeDesktopSession(target: target)
            progress?(WorkspaceLaunchProgress(workspaceName: workspace.name, target: target, phase: .openingWindows,
                                              preparingDesktop: true))
        }
        let service = NewWindowService.shared
        let baseProgress = target.map {
            WorkspaceLaunchProgress(workspaceName: workspace.name, target: $0, phase: .openingWindows)
        }
        let phaseProgress: WorkspaceLaunchPhaseHandler?
        if let baseProgress {
            phaseProgress = { phase in progress?(baseProgress.updating(phase)) }
        } else {
            phaseProgress = nil
        }
        var tokens: [NativeWindowToken] = []
        var phase = "prepare desktop"
        let started = ContinuousClock.now
        do {
            try await desktop?.prepare()
            if desktop != nil, let baseProgress { progress?(baseProgress) }
            for application in workspace.applications {
                try Task.checkCancellation()
                if !tokens.isEmpty { try await desktop?.ensureActive() }
                phase = "acquire"
                guard let url = urls[application.id] else { throw NativeSplitError.windowMissing }
                let running = NewWindowOperation().running(url)
                #if DEBUG
                Logger(subsystem: "local.twist-spaces", category: "WindowOpening").notice("Workspace id=\(workspace.id) app=\(application.bundleIdentifier, privacy: .public) running=\(running != nil) newWindows=\(action == .newWindows)")
                #endif
                do {
                    let token = try await WorkspaceWindowAcquisition.acquire(action: action, isRunning: running != nil, create: {
                        guard let running else { throw NativeSplitError.windowMissing }
                        return try await service.createWindowToken(in: running, desktop: desktop)
                    }, openAndMatch: {
                        phase = "launch"
                        try await WorkspaceLauncher.openApplication(url)
                        let current = try await waitForApplication(at: url)
                        phase = "capture"
                        // A normal launch may restore several windows. Match the actual focused window,
                        // not an arbitrary first window or an assumption that one process has one window.
                        return try await service.captureFocusedWindow(in: current, requireSingle: false)
                    })
                    tokens.append(token)
                    if let desktop {
                        phase = "prepare created window"
                        try await service.prepareCreatedWindow(token, desktop: desktop)
                    }
                } catch {
                    throw WindowApplicationError(applicationName: application.name, reason: error.localizedDescription)
                }
            }
            try await desktop?.ensureActive()
            desktop?.close()
            desktop = nil
            phase = "validate pair"
            guard tokens.count == 2 else { throw NativeSplitError.windowMissing }
            if let target, action == .newWindows {
                progress?(WorkspaceLaunchProgress(workspaceName: workspace.name, target: target, phase: .waitingForApplications))
            }
            let matches = try await service.matchedWindows(tokens)
            let origins = try await service.windowOrigins(tokens)
            // Matching an existing fullscreen window is useful on its own. Do not dismantle or
            // resize an existing fullscreen combination just to satisfy this new layout request.
            if let preserved = preservedLayoutResult(matches, origins: origins) {
                if let split = try await service.confirmedNativeSplit(left: tokens[0], right: tokens[1]),
                   let launch = ProjectTagLaunch(workspace: workspace, split: split) {
                    projectTag?(launch)
                }
                await service.release(tokens)
                return preserved
            }
            phase = "native split"
            let split = try await service.applyNativeSplit(left: tokens[0], right: tokens[1], percentage: workspace.leftPercentage,
                                                           target: action == .newWindows ? target : nil,
                                                           minimumWindowAge: minimumWindowAge,
                                                           progress: action == .newWindows ? phaseProgress : nil)
            if let launch = ProjectTagLaunch(workspace: workspace, split: split) {
                projectTag?(launch)
            }
            await service.release(tokens)
            return .splitApplied(split.percentage)
        } catch {
            Logger(subsystem: "local.twist-spaces", category: "WindowOpening").error("Workspace failed id=\(workspace.id) phase=\(phase, privacy: .public) elapsed=\(String(describing: started.duration(to: .now)), privacy: .public) error=\(error.localizedDescription, privacy: .private)")
            // Report only windows that still validate now, not stale tokens or a guessed match.
            let matches = try? await service.matchedWindows(tokens)
            await service.release(tokens)
            if let matches, !matches.isEmpty {
                return .windowsMatched(matches, .failed(error.localizedDescription))
            }
            throw error
        }
    }

    private static func waitForApplication(at url: URL) async throws -> ApplicationSnapshot {
        let operation = NewWindowOperation()
        let observation = WindowObservation(timeout: .seconds(2))
        repeat {
            if let current = operation.running(url) { return current }
        } while try await observation.wait()
        throw NativeSplitError.windowMissing
    }

    static func validateNewWindowTarget(_ target: NativeDisplayTarget?) throws -> NativeDisplayTarget {
        guard let target else { throw NativeSplitError.targetDisplayUnavailable }
        guard target.supportsIndependentSpaces else { throw NativeSplitError.separateSpacesDisabled }
        guard target.activeBounds() != nil else { throw NativeSplitError.targetDisplayUnavailable }
        return target
    }

    static func preservedLayoutResult(_ matches: [MatchedWindow], origins: [NativeWindowOrigin]) -> WorkspaceLaunchResult? {
        guard matches.count == 2, origins.count == matches.count,
              zip(matches, origins).contains(where: { $0.isFullscreen && $1 != .created }) else { return nil }
        return .windowsMatched(matches, .preserved)
    }
}
