import AppKit

@MainActor
struct NewWindowOperation {
    var running: @MainActor (URL) -> ApplicationSnapshot? = { url in
        NSWorkspace.shared.runningApplications.first {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL == url.standardizedFileURL
        }.map { ApplicationSnapshot(pid: $0.processIdentifier, name: $0.localizedName ?? url.lastPathComponent,
                                   bundleIdentifier: $0.bundleIdentifier, bundlePath: $0.bundleURL?.path) }
    }
    var launch: @MainActor (URL) async throws -> Void = WorkspaceLauncher.openApplication
    var prepare: @MainActor (NativeDesktopSession, ApplicationSnapshot, WorkspaceLaunchProgressHandler?) async throws -> Void = { desktop, application, progress in
        guard AccessibilityPermission.isTrusted else { throw NewWindowError.permissionRequired }
        try await desktop.prepare {
            progress?(WorkspaceLaunchProgress(workspaceName: application.name, target: desktop.target,
                                              phase: .openingWindows, preparingDesktop: true))
        }
    }
    var create: @MainActor (ApplicationSnapshot, NativeDesktopSession) async throws -> Void = { application, desktop in
        try await NewWindowService.shared.createWindow(in: application, desktop: desktop)
    }

    func open(_ url: URL, target: NativeDisplayTarget?, progress: WorkspaceLaunchProgressHandler?) async throws {
        if let application = running(url) {
            let desktop = NativeDesktopSession(target: try NativeWorkspaceOpening.validateNewWindowTarget(target))
            defer { desktop.close() }
            try await prepare(desktop, application, progress)
            try Task.checkCancellation()
            try await create(application, desktop)
        } else {
            // A stopped app starts normally once. Do not immediately add a second startup window.
            try await launch(url)
        }
    }
}
