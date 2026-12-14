import AppKit
import Combine

@MainActor
final class ApplicationUpdater: ObservableObject {
    static let shared = ApplicationUpdater()

    enum State {
        case idle, checking, current, available(AppRelease), downloading, replacing, failed(UpdateError)
    }

    @Published private(set) var state = State.idle

    var isReplacing: Bool {
        if case .replacing = state { return true }
        return false
    }

    func check(installed: String) async {
        switch state {
        case .checking, .downloading, .replacing: return
        default: break
        }
        state = .checking
        do {
            let release = try await GitHubReleases.check(installed: installed)
            state = release.map(State.available) ?? .current
        } catch {
            state = .failed(error as? UpdateError ?? .checkFailed)
        }
    }

    func install(_ release: AppRelease, installed: String, model: WorkspaceViewModel) async {
        guard case .available(let current) = state, release == current, !model.isBusy,
              !ApplicationRestarter.shared.isRestarting else { return }
        state = .downloading
        do {
            try await UpdateInstaller.install(release, installed: installed, application: Bundle.main.bundleURL) {
                guard !model.isBusy, !ApplicationRestarter.shared.isRestarting else { throw UpdateError.installFailed }
                self.state = .replacing
            }
            state = .idle
            NSApplication.shared.terminate(nil)
        } catch {
            state = .failed(error as? UpdateError ?? .installFailed)
        }
    }
}
