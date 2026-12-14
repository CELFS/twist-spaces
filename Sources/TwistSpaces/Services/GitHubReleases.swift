import CryptoKit
import Foundation

enum UpdateError: String, Error {
    case checkFailed, unsupported, changed, downloadFailed, invalidPackage, installFailed, relaunchFailed, rollbackFailed
}

struct AppRelease: Equatable, Sendable {
    let version: String
    let preview: Bool
    let archiveName: String
    let size: Int
    let sha256: String

    var downloadURL: URL {
        GitHubReleases.repository.appendingPathComponent("releases/download/v\(version)/\(archiveName)")
    }

    func verify(_ archive: URL) throws {
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        var hash = SHA256()
        var received = 0
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            received += chunk.count
            guard received <= size else { throw UpdateError.invalidPackage }
            hash.update(data: chunk)
        }
        guard received == size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw UpdateError.invalidPackage
        }
    }
}

enum GitHubReleases {
    #if arch(arm64)
    static let platform = (name: "arm64", cpu: CPU_TYPE_ARM64)
    #else
    static let platform = (name: "x86_64", cpu: CPU_TYPE_X86_64)
    #endif
    static let repository = URL(string: "https://github.com/CELFS/twist-spaces")!
    private static let endpoint = URL(string: "https://api.github.com/repos/CELFS/twist-spaces/releases?per_page=100")!

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int
            let digest: String?
        }
        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == version else { return nil }
        return numbers
    }

    static func latest(in data: Data, installed: String, architecture: String) throws -> AppRelease? {
        guard let current = components(installed) else { throw UpdateError.checkFailed }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases = try decoder.decode([Release].self, from: data)
        // The release workflow publishes previews. GitHub's latest-stable endpoint omits them.
        let newer = releases.compactMap { release -> (Release, [Int])? in
            guard !release.draft, release.tagName.first == "v",
                  let numbers = components(String(release.tagName.dropFirst())),
                  current.lexicographicallyPrecedes(numbers) else { return nil }
            return (release, numbers)
        }
        guard let (release, _) = newer.max(by: { $0.1.lexicographicallyPrecedes($1.1) }) else { return nil }
        let version = String(release.tagName.dropFirst())
        let name = "Twist-Spaces-\(version)-macOS-\(architecture).zip"
        guard let asset = release.assets.first(where: { $0.name == name }) else { throw UpdateError.unsupported }
        guard asset.size > 0, let digest = asset.digest, digest.hasPrefix("sha256:"),
              digest.utf8.count == 71, digest.dropFirst(7).allSatisfy({ $0.isHexDigit }) else {
            throw UpdateError.invalidPackage
        }
        return AppRelease(version: version, preview: release.prerelease, archiveName: name, size: asset.size,
                          sha256: digest.dropFirst(7).lowercased())
    }

    static func check(installed: String) async throws -> AppRelease? {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TwistSpaces/\(installed)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.checkFailed }
        return try latest(in: data, installed: installed, architecture: platform.name)
    }

    static func download(_ release: AppRelease, installed: String, to archive: URL) async throws {
        guard try await check(installed: installed) == release else { throw UpdateError.changed }
        let (file, response) = try await session.download(from: release.downloadURL)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.downloadFailed }
        try release.verify(file)
        try FileManager.default.moveItem(at: file, to: archive)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 300
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
    }()

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil, let host = url.host,
                  ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }
}
