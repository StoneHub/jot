import SwiftUI
import AppKit
import JotCore
import JotService

/// Every control row shares one grammar: a 20-point gutter for a symbol or status dot, a title with an optional caption, and the control on the right edge.
private struct ControlRow<Control: View>: View {
    var symbol: String? = nil
    var dot: Color? = nil
    let title: String
    var caption: String? = nil
    var secondary = false
    @ViewBuilder let control: () -> Control
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
                else if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
                else { Color.clear }
            }.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(secondary ? .callout : .body).foregroundStyle(secondary ? .secondary : .primary).lineLimit(1)
                if let caption { Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            control()
        }.frame(maxWidth: .infinity)
    }
}

struct ServiceControls: View {
    @ObservedObject var service: SpeechService
    var compact = false
    private var captureUnavailable: Bool { service.startupFailure != nil || service.isQuitting }
    private var statusDot: Color {
        if service.startupFailure != nil { return .red }
        if service.isQuitting { return .orange }
        return service.isPaused ? Color.secondary : .green
    }
    private var statusTitle: String {
        if service.startupFailure != nil { return "Startup failed" }
        if service.isQuitting { return "Quitting" }
        if service.preparingUpdate { return "Updating" }
        if service.switchingInput { return "Switching microphone" }
        if service.holdOnlyCapture { return "Dictating" }
        return service.isPaused ? "Paused" : (service.isTransitioning ? "Starting" : (service.ambientEnabled ? "Listening" : "Ready"))
    }
    private var statusCaption: String {
        if service.startupFailure != nil { return "Capture blocked · history preserved" }
        if service.isQuitting { return "Saving captured speech…" }
        if service.preparingUpdate { return "Saving captured speech…" }
        if service.switchingInput { return "Listening continues automatically" }
        if service.holdOnlyCapture { return "Microphone on for the hold" }
        if service.isPaused {
            if service.pauseRequested { return "Finishing…" }
            if service.isTransitioning { return "Releasing models…" }
            if let reason = service.recording.lastInterruption { return reason.statusCaption }
            if service.modelsLoaded { return "Microphone off · models loaded" }
            return service.modelsDownloaded ? "Models unloaded" : "Speech models not downloaded"
        }
        if service.modelState == .preparing { return "Loading models…" }
        return service.ambientEnabled ? "Saving speech locally" : "Starting microphone…"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlRow(dot: statusDot, title: statusTitle, caption: statusCaption) {
                PauseResumeButton(service: service)
            }
            if let failure = service.startupFailure {
                StartupFailureBanner(message: failure, historyUnavailable: service.library.store == nil)
            }
            Divider()
            MeetingControls(service: service)
            Divider()
            MicrophoneRow(service: service, capture: service.capture)
            ControlRow(symbol: "keyboard", title: "Dictation") {
                Toggle("Dictation", isOn: Binding(get: { service.dictationRequested }, set: { enabled in
                    if enabled { Task { await service.enableDictation() } } else { service.disableDictation() }
                })).labelsHidden().toggleStyle(.switch)
                    .disabled(captureUnavailable)
            }.help("Hold \(service.shortcut.displayName) to dictate, while listening or paused. Double-tap Fn only requests suggestions when enabled.")
            if service.dictationRequested, let conflict = service.fnShortcutConflict {
                ControlRow(symbol: "globe", title: "Fn also \(conflict)", caption: "Set the Globe key to Do Nothing", secondary: true) {
                    Button("Settings") { service.openKeyboardSettings() }.modifier(GlassButton())
                }.help("In System Settings → Keyboard, set \"Press 🌐 key to\" Do Nothing so holding Fn only dictates.")
            }
            if !captureUnavailable && service.dictationRequested && !service.modelsDownloaded { DictationModelsRow(service: service) }
            ControlRow(title: "Hold to talk", secondary: true) { ShortcutSettings(service: service) }
            ControlRow(title: "Keep Mac awake", caption: "While listening", secondary: true) {
                Toggle("Keep Mac awake while listening", isOn: $service.keepMacAwakeWhileListening).labelsHidden().toggleStyle(.switch)
            }.help("Prevents idle sleep while listening. Closing the lid can still put the Mac to sleep; Jot resumes listening after wake if it was listening before sleep.")
            ReviewSavedDictationButton(service: service).modifier(GlassButton())
            if !captureUnavailable && service.recoveryNotice.isEmpty && service.isPaused {
                Text("Resume to listen and save speech.").font(.caption).foregroundStyle(.secondary).padding(.leading, 30)
            }
            ServiceGuidance(service: service)
        }
    }
}

/// Persistent startup failure callout: stays visible while capture is blocked so Settings → Privacy recovery stays reachable.
private struct StartupFailureBanner: View {
    let message: String
    let historyUnavailable: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 4) {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                if historyUnavailable && !message.localizedCaseInsensitiveContains("Privacy") {
                    Text("Open General → Privacy to enter a history key, then quit and reopen Jot.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WellSurface())
        .accessibilityIdentifier("service-startup-error")
    }
}

/// The same first-run and recovery guidance stays available when navigation folds into an icon rail.
struct ServiceGuidance: View {
    @ObservedObject var service: SpeechService
    var showRecoveryAction = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showRecoveryAction, let failure = service.startupFailure {
                StartupFailureBanner(message: failure, historyUnavailable: service.library.store == nil)
            }
            if !service.recoveryNotice.isEmpty {
                if showRecoveryAction { ReviewSavedDictationButton(service: service).modifier(GlassButton()) }
                Text(service.recoveryNotice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, showRecoveryAction ? 0 : 30)
                    .accessibilityIdentifier("dictation-recovery-notice")
            }
            if let pending = service.downloadPrompt {
                Divider()
                ModelDownloadPrompt(service: service, bytes: pending)
            }
            if service.permissionsMissing {
                Divider()
                PermissionBanner(service: service)
            }
        }
    }
}

/// Pause or Resume, shared by the sidebar's status row and the narrow window's rail.
struct PauseResumeButton: View {
    @ObservedObject var service: SpeechService
    var iconOnly = false
    private var resumes: Bool { service.isPaused || service.microphoneOff }
    var body: some View {
        let button = Button {
            if resumes { service.prepare() } else { service.pause() }
        } label: {
            Label(resumes ? "Resume" : "Pause", systemImage: resumes ? "play.fill" : "pause.fill")
        }
        Group {
            if iconOnly { button.labelStyle(.iconOnly) } else { button }
        }
        .modifier(PrimaryGlassButton())
        .disabled(service.startupFailure != nil || service.isQuitting || service.preparingUpdate || (service.isPaused && service.isTransitioning))
        .help("Pause stops listening and finishes saving captured speech. The models stay loaded, so Resume is immediate.")
        .accessibilityIdentifier("service-pause-resume")
    }
}

/// Observes only the device list, so a device change redraws this row and not the whole card. Setup's microphone page shows it too.
struct MicrophoneRow: View {
    @ObservedObject var service: SpeechService
    @ObservedObject var capture: CaptureController
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ControlRow(symbol: "mic", title: "Microphone") {
                Picker("Microphone", selection: Binding(get: { capture.selectedInputUID }, set: { service.setInput(uid: $0) })) {
                    Text("System Default (\(capture.systemDefaultInputName))").tag("")
                    ForEach(capture.inputRows) { device in Text(device.name).tag(device.id) }
                }
                .labelsHidden().pickerStyle(.menu)
                .disabled(!service.canChangeInput)
            }
            .help("Change input while listening. Jot saves captured speech and continues on the selected microphone.")
            if service.ambientEnabled {
                ProgressView(value: Double(capture.inputLevel), total: Double(MicrophoneSignal.maxLevel))
                    .accessibilityLabel("Microphone input level")
                    .accessibilityValue("\(capture.inputLevel) of \(MicrophoneSignal.maxLevel)")
                    .padding(.leading, 30)
            }
            Toggle("Switch silent microphones", isOn: $service.automaticMicrophone)
                .font(.caption).toggleStyle(.checkbox).padding(.leading, 30)
                .disabled(service.startupFailure != nil || service.isQuitting)
                .help("After ten seconds with no input signal, try other connected microphones. Keep one that receives sound, or return to the original if none does.")
            if capture.findingInput {
                Text("Checking connected microphones for sound…").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 30)
            } else if capture.inputIsSilent && service.ambientEnabled {
                Text("No input signal. A closed MacBook lid can disable its built-in microphone. Choose another input above.")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 30)
            }
        }
    }
}

/// The menu's last line of the recording session. Observes the rows, so each saved row redraws this line and not the menu.
private struct LastSentence: View {
    @ObservedObject var library: SessionLibrary
    @ObservedObject var timeline: ListeningTimeline
    var body: some View {
        if let last = library.recent.first(where: { $0.sessionID == timeline.activeSessionID }) {
            Text(last.text).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                .help("Last transcribed sentence")
        }
    }
}

/// One row to record a named meeting; ending it saves the transcript and shows the file.
private struct MeetingControls: View {
    @ObservedObject var service: SpeechService
    @State private var naming = false
    @State private var draft = ""
    @State private var working = false
    var body: some View {
        if let title = service.meetingTitle {
            ControlRow(dot: service.ambientEnabled ? .red : Color.secondary, title: title, caption: caption) {
                Button(working ? "Saving…" : "End") {
                    working = true
                    Task { _ = try? await service.endMeeting(); working = false }
                }.modifier(PrimaryGlassButton()).disabled(working || service.isQuitting).accessibilityIdentifier("end-meeting")
            }
        } else if naming {
            VStack(alignment: .leading, spacing: 8) {
                ControlRow(symbol: "record.circle", title: "Meeting", caption: "Name it, then start") { EmptyView() }
                HStack(spacing: 8) {
                    TextField("Meeting name", text: $draft).textFieldStyle(.roundedBorder).onSubmit { start() }
                    Button("Start") { start() }.modifier(PrimaryGlassButton())
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || working || service.startupFailure != nil || service.isQuitting)
                    Button("Cancel") { naming = false; draft = "" }.modifier(GlassButton())
                }.padding(.leading, 30)
            }
        } else {
            ControlRow(symbol: "record.circle", title: "Meeting", caption: "Give a conversation a name") {
                Button("Start") { naming = true }.modifier(GlassButton()).accessibilityIdentifier("start-meeting")
                    .disabled(service.startupFailure != nil || service.isQuitting)
                    .help("Ending it saves Markdown to Documents/Jot Sessions.")
            }
        }
    }
    /// An automatic pause keeps the meeting for Resume; the row must not claim to record until capture is back.
    private var caption: String { service.isPaused ? "Paused, resumes with Jot" : (service.ambientEnabled ? "Recording" : "Starting") }
    private func start() {
        let title = draft.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        working = true
        Task { await service.startMeeting(title); working = false; naming = false; draft = "" }
    }
}

/// Dictation switched on before any model download: the shortcut would only be refused, so the row offers the download.
/// It loads the models with the microphone off, which is all a hold while paused needs.
private struct DictationModelsRow: View {
    @ObservedObject var service: SpeechService
    private var downloading: Bool { service.modelState == .preparing }
    var body: some View {
        ControlRow(symbol: "arrow.down.circle", title: "Speech models needed",
                   caption: downloading ? "Downloading…" : "\(service.shortcut.displayName) works after the download", secondary: true) {
            Button("Download") { service.prepareModelsOnly() }.modifier(PrimaryGlassButton())
                .disabled(downloading || service.ambientEnabled)
        }
        .help("Jot downloads about \(ModelCache.formatted(service.expectedModelBytes)) of speech models once, then dictates on this Mac. The microphone stays off.")
        .accessibilityIdentifier("dictation-download-models")
    }
}

/// Asks before the first model download so the user chooses when to spend the bandwidth.
private struct ModelDownloadPrompt: View {
    @ObservedObject var service: SpeechService
    let bytes: Int64
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Download speech models?").font(.headline)
                InfoButton(title: "Model sizes", detail: "Sizes are approximate and depend on the published model revision.")
            }
            Text("Jot downloads \(ModelCache.formatted(bytes)) once, then transcribes and separates speakers on this Mac without sending audio anywhere.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(service.expectedModels) { model in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.name).font(.callout)
                        Text(model.purpose).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(model.bytes == 0 ? "Built in" : ModelCache.formatted(model.bytes))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Not now") { service.downloadPrompt = nil }.modifier(GlassButton())
                Spacer()
                Button("Download") { service.prepare(confirmingDownload: true) }.modifier(PrimaryGlassButton())
                    .accessibilityIdentifier("confirm-model-download")
            }
        }
    }
}

/// Stays visible until every permission is granted; the one button does whatever macOS still allows.
private struct PermissionBanner: View {
    @ObservedObject var service: SpeechService
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(service.missingPermissionText).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Fix") { service.fixPermissions() }.modifier(PrimaryGlassButton())
                .accessibilityIdentifier("fix-permissions")
        }
    }
}

/// Observe resource samples only inside the meters, without rebuilding their parent.
struct ResourceReadoutView<Content: View>: View {
    @ObservedObject var readout: ResourceReadout
    @State private var reader = UUID()
    @ViewBuilder var content: (ResourceSnapshot) -> Content

    var body: some View {
        content(readout.snapshot)
            .background(WindowVisibility { readout.setVisible($0, reader: reader) })
    }
}

struct MenuControls: View {
    @Environment(\.jotAccent) private var accent
    @ObservedObject var service: SpeechService
    let delegate: JotDelegate
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                JotBrand(compact: true)
                Spacer()
                Button("Open", systemImage: "arrow.up.forward") {
                    delegate.openAction = { openWindow(id: "main") }
                    delegate.showWindow()
                }.modifier(GlassButton())
            }
            ServiceControls(service: service, compact: true)
                .padding(JotTheme.Padding.card).modifier(GlassSurface(accent: JotTheme.Tint.panel))
            AppUpdateMenuLine(updater: delegate.updater) {
                delegate.openAction = { openWindow(id: "main") }
                delegate.showUpdates()
            }
            HStack {
                ResourceReadoutView(readout: service.resourceReadout) { resources in
                    Text("CPU \(resources.cpuText) · \(resources.memoryText)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if service.startupFailure == nil && !service.isQuitting && service.modelsLoaded && !service.isTransitioning {
                    Button("Unload Models") { service.unloadModels() }.buttonStyle(.plain)
                        .help("Frees the speech models' memory. Listening stops first; Resume loads them again.")
                }
                Button(service.isQuitting ? "Quitting…" : "Quit") { NSApp.terminate(nil) }.buttonStyle(.plain)
            }
            if service.ambientEnabled { LastSentence(library: service.library, timeline: service.timeline) }
        }.padding(18).frame(width: 350)
            .modifier(GlassStage()).background(JotBackdrop()).tint(accent)
    }
}
