import SwiftUI
import AppKit
import JotCore
import JotService

/// Observed update wiring stays separate from the pure card used in owned window checks.
private struct AppUpdateRow: View {
    @ObservedObject var updater: AppUpdater
    @ObservedObject var service: SpeechService
    var body: some View {
        AppUpdateCard(state: updater.state, isBusy: updater.isBusy,
                      check: updater.check, install: { updater.install(service: service) })
    }
}

/// A dot on Models & updates while a newer release waits. Its own view, so download progress redraws only the dot.
struct AppUpdateDot: View {
    @Environment(\.jotAccent) private var accent
    @ObservedObject var updater: AppUpdater
    let size: CGFloat
    var body: some View {
        if case .available = updater.state {
            Circle().fill(accent).frame(width: size, height: size).accessibilityLabel("Update available")
        }
    }
}

/// The menu bar line a newer release leaves. It opens Models & updates rather than updating from the menu, so the
/// release notes and the Update Jot button are seen first.
struct AppUpdateMenuLine: View {
    @Environment(\.jotAccent) private var accent
    @ObservedObject var updater: AppUpdater
    let open: () -> Void
    var body: some View {
        if case .available(let release) = updater.state {
            Button(action: open) {
                Label("Jot \(release.version.description) is available", systemImage: "arrow.down.circle")
                    .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain).foregroundStyle(accent)
            .help("Opens Models & updates, where Update Jot installs it.")
        }
    }
}

struct AppUpdateCard: View {
    let state: AppUpdater.State
    let isBusy: Bool
    let check: () -> Void
    let install: () -> Void

    var body: some View {
        JotCard {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { identity.fixedSize(); Spacer(minLength: 8); actions.fixedSize() }
                    VStack(alignment: .leading, spacing: 14) { identity; actions }
                }
                switch state {
                case .idle:
                    Text("Check for a new Jot release when you’re ready.").font(.callout).foregroundStyle(.secondary)
                case .checking:
                    Label("Checking GitHub releases…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.callout).foregroundStyle(.secondary)
                case .upToDate(let version):
                    Label("Jot \(version) is the latest release.", systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                case .available(let release):
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Version \(release.version.description) is available.").font(.callout.weight(.medium))
                        if !release.firstNoteLine.isEmpty {
                            Text(release.firstNoteLine).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                case .downloading(let fraction):
                    ProgressView(value: fraction) { Text("Downloading update…").font(.caption).foregroundStyle(.secondary) }
                case .finishing:
                    Text("Saving captured speech before relaunching…").font(.callout).foregroundStyle(.secondary)
                case .installing:
                    Text("Verifying and installing…").font(.callout).foregroundStyle(.secondary)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("app-update-card")
    }

    private var identity: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.circle.fill").font(JotTheme.Display.identityIcon)
                .foregroundStyle(.tint).frame(width: 48, height: 48)
                .modifier(AccentFill(strength: JotTheme.Tint.wash, shape: RoundedRectangle(cornerRadius: JotTheme.Radius.panel)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Jot").font(JotTheme.Display.brand)
                Text("Version \(JotVersion.current) on this Mac").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if case .available(let release) = state {
            HStack(spacing: 10) {
                Link("Release notes", destination: release.pageURL)
                Button("Update Jot", action: install).modifier(PrimaryGlassButton())
                    .accessibilityIdentifier("app-install-update")
                    .help("Downloads the release, saves captured speech, and relaunches Jot. Listening resumes automatically.")
            }
        } else {
            Button(state == .checking ? "Checking…" : "Check for updates", action: check)
                .disabled(isBusy).modifier(GlassButton())
                .accessibilityIdentifier("app-check-updates")
        }
    }
}

/// App releases are checked on demand and, while General → Privacy → Check for updates daily is on, once a day.
struct ModelsUpdatesView: View {
    @ObservedObject var service: SpeechService
    @ObservedObject var updater: AppUpdater

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                AppUpdateRow(updater: updater, service: service)
                localModels
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
        }
    }

    private var localModels: some View {
        JotCard {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 16) { modelIdentity; Spacer(minLength: 8); fluidAudioLink.fixedSize() }
                    VStack(alignment: .leading, spacing: 12) { modelIdentity; fluidAudioLink }
                }
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 16) {
                        Text("Speech engine").font(.callout)
                        Spacer(minLength: 8)
                        enginePicker.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Speech engine").font(.callout)
                        enginePicker
                    }
                }
            }
        }
    }

    private var enginePicker: some View {
        Picker("Speech engine", selection: $service.recognitionEngine) {
            Text(RecognitionEngineChoice.parakeet.title)
                .tag(RecognitionEngineChoice.parakeet)
            Text(RecognitionEngineChoice.apple.title)
                .tag(RecognitionEngineChoice.apple)
                .disabled(!service.appleSpeechAvailable)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .disabled(service.ambientEnabled || service.dictation.isActive || service.dictation.isPending || service.isTransitioning)
        .accessibilityIdentifier("speech-engine-picker")
    }

    private var modelIdentity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Speech models", systemImage: "square.stack.3d.up").font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { readiness; cacheSize }
                VStack(alignment: .leading, spacing: 6) { readiness; cacheSize }
            }
        }
    }

    private var readiness: some View {
        ModelsStatusBadge(title: readinessTitle, symbol: service.modelsLoaded ? "checkmark.circle" : "circle",
                          warning: service.modelState == .failed)
    }

    private var readinessTitle: String {
        switch service.modelState {
        case .ready: "Loaded and ready"
        case .preparing: "Loading models…"
        case .notLoaded: "Not loaded"
        case .unloaded: "Unloaded"
        case .unloading: "Unloading models…"
        case .failed: "Model loading failed"
        }
    }

    private var cacheSize: some View {
        Text(service.cachedModelBytes > 0 ? "\(ModelCache.formatted(service.cachedModelBytes)) in local cache" : "No cache recorded yet")
            .font(.caption).foregroundStyle(.secondary)
    }

    private var fluidAudioLink: some View {
        Link("FluidAudio releases", destination: URL(string: "https://github.com/FluidInference/FluidAudio/releases")!)
            .font(.caption)
    }
}

private struct ModelsStatusBadge: View {
    @Environment(\.jotAccent) private var accent
    let title: String
    let symbol: String
    var warning = false
    var body: some View {
        Label(title, systemImage: symbol).font(.caption.weight(.medium))
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background((warning ? Color.orange : accent).opacity(JotTheme.Tint.chip), in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
    }
}
