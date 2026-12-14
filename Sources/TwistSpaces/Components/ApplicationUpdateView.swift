import SwiftUI

struct ApplicationUpdateView: View {
    let installed: String
    @ObservedObject var model: WorkspaceViewModel
    @ObservedObject private var updater = ApplicationUpdater.shared
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 8) {
            switch updater.state {
            case .idle, .checking:
                status("update.checking")
            case .current:
                Text(L10n.text("update.current")).foregroundStyle(.secondary)
                checkButton
            case .available(let release):
                Text(verbatim: String(format: L10n.text(release.preview ? "update.preview" : "update.available"),
                                      release.version))
                HStack {
                    checkButton
                    Button(L10n.text("update.install")) { confirming = true }
                        .buttonStyle(AppNativeButtonStyle(prominent: true))
                        .disabled(model.isBusy)
                        .confirmationDialog(
                            String(format: L10n.text("update.confirm"), release.version),
                            isPresented: $confirming, titleVisibility: .visible
                        ) {
                            Button(L10n.text("update.install")) {
                                Task { await updater.install(release, installed: installed, model: model) }
                            }
                            Button(L10n.text("workspace.cancel"), role: .cancel) {}
                        } message: {
                            Text(L10n.text("update.permissionNotice"))
                        }
                }
            case .downloading:
                status("update.downloading")
            case .replacing:
                status("update.replacing")
            case .failed(let error):
                Text(L10n.text("update.error.\(error.rawValue)"))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                checkButton
            }
        }
        .onAppear { check() }
    }

    private var checkButton: some View {
        Button(L10n.text("update.check"), action: check)
    }

    private func check() {
        Task { await updater.check(installed: installed) }
    }

    private func status(_ key: String) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(L10n.text(key)).foregroundStyle(.secondary)
        }
    }
}
