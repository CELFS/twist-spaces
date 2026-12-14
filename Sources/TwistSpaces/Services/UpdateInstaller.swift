import AppKit
import Darwin

enum UpdateInstaller {
    static func install(_ release: AppRelease, installed: String, application: URL,
                        willReplace: @MainActor @Sendable () throws -> Void) async throws {
        let manager = FileManager.default
        guard application.pathExtension == "app", application.resolvingSymlinksInPath().path == application.path,
              try version(of: application) == installed else { throw UpdateError.installFailed }
        let stage = application.deletingLastPathComponent()
            .appendingPathComponent(".twist-spaces-update-\(ProcessInfo.processInfo.globallyUniqueString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepBackup = false
        defer { if !keepBackup { try? manager.removeItem(at: stage) } }

        let archive = stage.appendingPathComponent(release.archiveName)
        do { try await GitHubReleases.download(release, installed: installed, to: archive) }
        catch let error as UpdateError { throw error }
        catch { throw UpdateError.downloadFailed }

        let replacement: URL
        do { replacement = try unpack(archive, into: stage, version: release.version) }
        catch { throw UpdateError.invalidPackage }
        try Task.checkCancellation()
        try await willReplace()
        let lock = open(application.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard lock >= 0 else { throw UpdateError.installFailed }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, try version(of: application) == installed else {
            throw UpdateError.changed
        }
        do {
            try await replace(application, with: replacement, launch: launch)
        } catch UpdateError.rollbackFailed {
            // The old app is still in the staging directory. Never remove the only recovery copy.
            keepBackup = true
            throw UpdateError.rollbackFailed
        }
    }

    private static func version(of app: URL) throws -> String {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "local.twist-spaces",
              plist["CFBundleExecutable"] as? String == "TwistSpaces",
              let version = plist["CFBundleShortVersionString"] as? String else { throw UpdateError.invalidPackage }
        return version
    }

    static func unpack(_ archive: URL, into stage: URL, version expected: String) throws -> URL {
        let app = stage.appendingPathComponent("Twist Spaces.app", isDirectory: true)
        // Extract only the expected bundle, using the system archive reader's path and symlink checks.
        try run("/usr/bin/tar", ["-xf", archive.path, "-C", stage.path, "--no-same-owner", "Twist Spaces.app"])
        let executable = app.appendingPathComponent("Contents/MacOS/TwistSpaces")
        let resources = app.appendingPathComponent("Contents/Resources/TwistSpaces_TwistSpaces.bundle")
        guard [app, executable, resources, app.appendingPathComponent("Contents/Info.plist")].allSatisfy({
            $0.resolvingSymlinksInPath().path == $0.path && FileManager.default.fileExists(atPath: $0.path)
        }), FileManager.default.isExecutableFile(atPath: executable.path),
            try version(of: app) == expected else { throw UpdateError.invalidPackage }
        guard let architectures = Bundle(url: app)?.executableArchitectures,
              architectures.contains(NSNumber(value: GitHubReleases.platform.cpu)) else {
            throw UpdateError.invalidPackage
        }
        try run("/usr/bin/codesign", ["--verify", "--strict", app.path])
        return app
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw UpdateError.invalidPackage }
    }

    static func replace(_ current: URL, with replacement: URL,
                        launch: @Sendable (URL) async throws -> Void) async throws {
        // Both directories are on the same volume. Keep the original until the new process launches.
        guard renamex_np(current.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError.installFailed
        }
        do { try await launch(current) }
        catch {
            guard renamex_np(current.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
                throw UpdateError.rollbackFailed
            }
            throw UpdateError.relaunchFailed
        }
    }

    @MainActor
    private static func launch(_ application: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        let running = try await NSWorkspace.shared.openApplication(at: application, configuration: config)
        guard running.processIdentifier != getpid(), !running.isTerminated,
              running.bundleURL?.standardizedFileURL.path == application.standardizedFileURL.path else {
            throw UpdateError.relaunchFailed
        }
    }
}
