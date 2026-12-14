import AppKit
import Testing
@testable import TwistSpaces

@Test @MainActor func restartSchedulesRelaunchBeforeQuittingAndRejectsRepeatedClicks() {
    var calls: [String] = []
    let restarter = ApplicationRestarter(scheduleRelaunch: { calls.append("schedule") },
                                        terminate: { calls.append("terminate") },
                                        reportError: { _ in calls.append("error") })
    restarter.restart(nil)
    restarter.restart(nil)
    #expect(calls == ["schedule", "terminate"])
    #expect(restarter.isRestarting)
}

@Test @MainActor func failedRestartKeepsTheAppOpenAndAllowsRetry() {
    var attempts = 0
    var terminations = 0
    var errors = 0
    let restarter = ApplicationRestarter(scheduleRelaunch: {
        attempts += 1
        if attempts == 1 { throw CocoaError(.executableNotLoadable) }
    }, terminate: { terminations += 1 }, reportError: { _ in errors += 1 })
    restarter.restart(nil)
    #expect(!restarter.isRestarting)
    // Error reporting must finish without quitting the current app.
    #expect(terminations == 0)
    #expect(errors == 1)
    restarter.restart(nil)
    #expect(attempts == 2)
    #expect(terminations == 1)
    #expect(restarter.isRestarting)
}

@Test @MainActor func restartRejectsAMissingApplicationBundle() {
    #expect(throws: (any Error).self) {
        try ApplicationRestarter.scheduleRelaunch(applicationURL: URL(fileURLWithPath: "/missing/Twist Spaces.app"))
    }
}

@Test @MainActor func relaunchWaitsForExitAndPreservesTheExactApplicationPath() async throws {
    let parent = Process()
    let input = Pipe()
    parent.executableURL = URL(fileURLWithPath: "/bin/cat")
    parent.standardInput = input
    parent.standardOutput = FileHandle.nullDevice
    try parent.run()
    defer {
        try? input.fileHandleForWriting.close()
        if parent.isRunning { parent.terminate() }
    }

    let applicationURL = URL(fileURLWithPath: "/Applications/Twist 'Spaces' $(literal).app")
    // Echo records the arguments without opening an app or interacting with the desktop.
    let helper = ApplicationRestarter.makeRelaunchProcess(applicationURL: applicationURL,
                                                         processIdentifier: parent.processIdentifier,
                                                         openerURL: URL(fileURLWithPath: "/bin/echo"))
    let output = Pipe()
    helper.standardOutput = output
    try helper.run()
    defer { if helper.isRunning { helper.terminate() } }
    try await Task.sleep(for: .milliseconds(50))
    #expect(parent.isRunning)
    #expect(helper.isRunning)
    // Close the pipe to control the exact exit boundary, independent of test scheduling.
    try input.fileHandleForWriting.close()
    for _ in 0..<100 {
        if !helper.isRunning { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(!helper.isRunning)
    #expect(!parent.isRunning)
    #expect(helper.terminationStatus == 0)
    #expect(String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) == applicationURL.path)
}

@Test func updatesMatchPublishedPackagesAndNeverDowngrade() throws {
    let hash = String(repeating: "a", count: 64)
    func release(_ version: String, draft: Bool = false, digest: String? = nil) -> String {
        """
        {"tag_name":"v\(version)","draft":\(draft),"prerelease":true,"assets":[
          {"name":"Twist-Spaces-\(version)-macOS-arm64.zip","size":3,"digest":"sha256:\(digest ?? hash)"}
        ]}
        """
    }
    let data = Data("[\(release("1.9.0")),\(release("2.0.0", draft: true)),\(release("1.10.0"))]".utf8)
    let available = try GitHubReleases.latest(in: data, installed: "1.9.0", architecture: "arm64")
    let update = try #require(available)
    #expect(update.version == "1.10.0")
    #expect(update.preview)
    #expect(update.downloadURL.absoluteString == "https://github.com/CELFS/twist-spaces/releases/download/v1.10.0/Twist-Spaces-1.10.0-macOS-arm64.zip")
    #expect(try GitHubReleases.latest(in: data, installed: "1.10.0", architecture: "arm64") == nil)
    #expect(try GitHubReleases.latest(in: data, installed: "1.11.0", architecture: "arm64") == nil)
    #expect(throws: UpdateError.unsupported) {
        try GitHubReleases.latest(in: data, installed: "1.9.0", architecture: "x86_64")
    }
    #expect(throws: UpdateError.invalidPackage) {
        try GitHubReleases.latest(in: Data("[\(release("1.10.0", digest: "bad"))]".utf8),
                                  installed: "1.9.0", architecture: "arm64")
    }
}

@Test func updateRestoresOriginalBundleOnLaunchFailure() async throws {
    let manager = FileManager.default
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/update-\(ProcessInfo.processInfo.globallyUniqueString)")
    let original = root.appendingPathComponent("Twist Spaces.app")
    let staged = root.appendingPathComponent("Staged.app")
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    for bundle in [original, staged] { try manager.createDirectory(at: bundle, withIntermediateDirectories: false) }
    let marker = original.appendingPathComponent("version")
    try Data("old".utf8).write(to: marker)
    try Data("new".utf8).write(to: staged.appendingPathComponent("version"))
    let release = AppRelease(version: "1.10.0", preview: true, archiveName: "update.zip", size: 3,
                             sha256: String(repeating: "a", count: 64))
    #expect(throws: UpdateError.invalidPackage) { try release.verify(marker) }
    await #expect(throws: UpdateError.relaunchFailed) {
        try await UpdateInstaller.replace(original, with: staged) { url in
            #expect(url == original)
            #expect(try Data(contentsOf: marker) == Data("new".utf8))
            throw CocoaError(.executableNotLoadable)
        }
    }
    #expect(try Data(contentsOf: marker) == Data("old".utf8))
    try await UpdateInstaller.replace(original, with: staged) { _ in }
    #expect(try Data(contentsOf: marker) == Data("new".utf8))
}
