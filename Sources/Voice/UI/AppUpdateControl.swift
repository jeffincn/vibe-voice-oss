import SwiftUI

@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    enum State {
        case idle, checking, current, available(UpdateDownload), downloading, installing, failed(L10n.Key)

        var label: String {
            switch self {
            case .idle, .failed: return L10n.t(.updateCheck)
            case .checking: return L10n.t(.updateChecking)
            case .current: return L10n.t(.updateCurrent, AppVersion.shortLabel)
            case .available(let download): return L10n.t(.updateInstall, download.version)
            case .downloading: return L10n.t(.updateDownloading)
            case .installing: return L10n.t(.updateRestarting)
            }
        }

        var pending: Bool {
            switch self {
            case .checking, .installing, .downloading: true
            default: false
            }
        }
    }

    @Published private(set) var state = State.idle

    func perform(_ appState: AppState) {
        guard !state.pending else { return }
        if case .available(let download) = state {
            guard appState.canInstallUpdate else { return }
            state = .downloading
            Task { await install(download, appState: appState) }
        } else {
            state = .checking
            Task {
                do {
                    let release = try await LinghanRelease.latest()
                    if let update = try release.update(from: AppVersion.marketing) {
                        state = .available(update)
                    } else {
                        state = .current
                    }
                } catch UpdateFailure.invalidPackage {
                    state = .failed(.updateRejected)
                } catch {
                    state = .failed(.updateCheckFailed)
                }
            }
        }
    }

    private func install(_ download: UpdateDownload, appState: AppState) async {
        let installed = Bundle.main.bundleURL
        var cleanup: URL?
        var paused = false
        defer { if let cleanup { try? FileManager.default.removeItem(at: cleanup) } }
        do {
            let payload = try await download.stage(for: installed)
            cleanup = payload.folder
            let swaps = try await Task.detached(priority: .userInitiated) {
                try payload.replacements(for: installed)
            }.value
            guard appState.pauseForUpdate() else {
                state = .available(download)
                return
            }
            paused = true
            state = .installing
            let oldInputs = NSRunningApplication.runningApplications(
                withBundleIdentifier: "app.vibevoice.oss.inputmethod.pinyin"
            )
            try await BundleSwap.install(swaps) {
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                config.activates = false
                let launched: NSRunningApplication
                do {
                    launched = try await NSWorkspace.shared.openApplication(at: installed, configuration: config)
                } catch {
                    throw UpdateFailure.location
                }
                guard launched.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      !launched.isTerminated else { throw UpdateFailure.location }
            }
            if swaps.count > 1 {
                for app in oldInputs { app.terminate() }
            }
            try? FileManager.default.removeItem(at: payload.folder)
            cleanup = nil
            NSApp.terminate(nil)
        } catch {
            if paused { appState.resumeAfterUpdateFailure() }
            switch error {
            case UpdateFailure.cancelled:
                state = .available(download)
            case UpdateFailure.incomplete:
                state = .failed(.updateIncomplete)
            case UpdateFailure.checksum:
                state = .failed(.updateChecksum)
            case UpdateFailure.installedSignature:
                state = .failed(.updateInstalledSignature)
            case UpdateFailure.missingTeam:
                state = .failed(.updateMissingTeam)
            case UpdateFailure.teamMismatch:
                state = .failed(.updateTeamMismatch)
            case UpdateFailure.signature:
                state = .failed(.updateSignature)
            case UpdateFailure.invalidPackage:
                state = .failed(.updateRejected)
            case UpdateFailure.recovery:
                // Never delete the previous bundle if the reverse swap failed.
                cleanup = nil
                state = .failed(.updateRecovery)
            case UpdateFailure.location, is CocoaError:
                state = .failed(.updateLocation)
            default:
                state = .failed(.updateDownloadFailed)
            }
        }
    }
}

struct AppUpdateControl: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        let busy = !appState.canInstallUpdate
        VStack(alignment: .leading, spacing: 4) {
            Button {
                updater.perform(appState)
            } label: {
                HStack(spacing: 7) {
                    if updater.state.pending {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(updater.state.label)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .buttonStyle(.plain)
            .disabled(updater.state.pending || busy)
            if case .failed(let reason) = updater.state {
                Text(L10n.t(reason)).font(.caption).fixedSize(horizontal: false, vertical: true)
                Link(L10n.t(.updateReleases), destination: LinghanRelease.releases).font(.caption)
            } else if busy && !updater.state.pending {
                Text(L10n.t(.updateBusy)).font(.caption).foregroundStyle(.secondary)
            } else if case .available = updater.state {
                Link(L10n.t(.updateReleases), destination: LinghanRelease.releases).font(.caption)
            }
        }
    }
}
