import AppKit
import JotCore
import JotService
import SwiftUI

/// Optional display overrides for isolated `JotWindowChecks` so the menu bar flyout can be
/// rendered across states without touching live capture, microphones, or private history.
struct MenuFlyoutFixture {
    var isListening: Bool?
    var modelsDownloaded: Bool?
    var modelsLoaded: Bool?
    var hideFnConflict: Bool = false
    var meetingTitle: String?
    var meetingStartedAt: Date?
    var speaker: String?
    var text: String?
    var inputLevel: Int?
    var inputName: String?
    var forceVisible: Bool = false
}

/// The menu bar flyout (Live Strip layout): native Liquid Glass popover, live transcript preview,
/// paired Meeting and Dictation pills, inline microphone switcher, and capsule footer actions.
struct MenuControls: View {
    @Environment(\.jotAccent) private var accent
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var service: SpeechService
    let delegate: JotDelegate
    var fixture: MenuFlyoutFixture? = nil

    @State private var isVisible = false
    @State private var namingMeeting = false
    @State private var meetingDraft = ""
    @State private var meetingWorking = false
    @FocusState private var meetingFieldFocused: Bool

    private var effectiveVisible: Bool { fixture?.forceVisible == true || isVisible }
    private var captureUnavailable: Bool { service.startupFailure != nil || service.isQuitting }
    private var isListening: Bool { fixture?.isListening ?? service.ambientEnabled }
    private var isPaused: Bool {
        if let forced = fixture?.isListening { return !forced }
        return service.isPaused || service.microphoneOff
    }
    private var activeMeetingTitle: String? { fixture?.meetingTitle ?? service.meetingTitle }
    private var activeMeetingStart: Date? { fixture?.meetingStartedAt ?? service.meetingStartedAt }
    private var effectiveModelsDownloaded: Bool { fixture?.modelsDownloaded ?? service.modelsDownloaded }
    private var effectiveModelsLoaded: Bool { fixture?.modelsLoaded ?? service.modelsLoaded }
    private var effectiveFnConflict: String? { fixture?.hideFnConflict == true ? nil : service.fnShortcutConflict }

    private var statusDot: Color {
        if service.startupFailure != nil { return .red }
        if service.isQuitting || service.preparingUpdate { return .orange }
        if activeMeetingTitle != nil && isListening { return .red }
        if isListening || service.holdOnlyCapture { return .green }
        return .secondary
    }

    private var statusTitle: String {
        if service.startupFailure != nil { return "Startup failed" }
        if service.isQuitting { return "Quitting" }
        if service.preparingUpdate { return "Updating" }
        if service.switchingInput { return "Switching microphone" }
        if let title = activeMeetingTitle { return title }
        if service.holdOnlyCapture { return "Dictating" }
        if isPaused { return "Paused" }
        if service.isTransitioning { return "Starting" }
        return isListening ? "Listening" : "Ready"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let failure = service.startupFailure {
                StartupFailureBanner(message: failure, historyUnavailable: service.library.store == nil)
            } else {
                liveStripWell
            }
            attentionSlot
            actionRow
            if namingMeeting && activeMeetingTitle == nil {
                meetingNameBar
            }
            if effectiveVisible {
                MenuMicrophoneRow(service: service, capture: service.capture, overrideName: fixture?.inputName)
            } else {
                MenuMicrophonePlaceholder(name: fixture?.inputName ?? "Microphone")
            }
            Divider()
            footer
        }
        .padding(JotTheme.Padding.row)
        .frame(width: 308)
        .modifier(GlassStage(spacing: 10))
        .tint(accent)
        .background(WindowVisibility { isVisible = $0 })
        .onChange(of: effectiveVisible) { _, visible in
            if !visible {
                namingMeeting = false
                meetingDraft = ""
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(statusDot)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(statusTitle)
                    .font(.headline)
                    .lineLimit(1)
                statusSubtitle
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                if isPaused { service.prepare() } else { service.pause() }
            } label: {
                Text(isPaused ? "Resume" : "Pause")
            }
            .modifier(GlassPillButton(prominent: isPaused))
            .controlSize(.small)
            .disabled(service.startupFailure != nil || service.isQuitting || service.preparingUpdate || (service.isPaused && service.isTransitioning))
            .help(isPaused ? "Resume listening" : "Pause listening and save captured speech")
            .accessibilityIdentifier("service-pause-resume")
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var statusSubtitle: some View {
        if service.startupFailure != nil {
            Text("Capture blocked · history preserved")
        } else if service.isQuitting || service.preparingUpdate {
            Text("Saving captured speech…")
        } else if service.switchingInput {
            Text("Continuing automatically")
        } else if activeMeetingTitle != nil {
            if isPaused {
                Text("Paused · resumes with Jot")
            } else if isListening, let start = activeMeetingStart {
                MenuMeetingSubtitle(startedAt: start, ticking: effectiveVisible)
            } else {
                Text("Starting")
            }
        } else if service.holdOnlyCapture {
            Text("Microphone on for hold")
        } else if isPaused {
            Text(pausedSubtitle)
        } else if service.modelState == .preparing {
            Text("Loading models…")
        } else if isListening {
            if let overrideName = fixture?.inputName {
                Text(overrideName)
            } else if effectiveVisible {
                MenuActiveMicSubtitle(capture: service.capture)
            } else {
                Text("Listening")
            }
        } else {
            Text("Starting microphone…")
        }
    }

    private var pausedSubtitle: String {
        if service.pauseRequested { return "Finishing…" }
        if service.isTransitioning { return "Releasing models…" }
        if let reason = service.recording.lastInterruption { return reason.statusCaption }
        if effectiveModelsLoaded { return "Microphone off · ready" }
        return effectiveModelsDownloaded ? "Microphone off" : "Speech models not downloaded"
    }

    // MARK: - Live Strip Well

    private var liveStripWell: some View {
        Button {
            openLiveWindow()
        } label: {
            Group {
                if isListening {
                    if let fixture, fixture.text != nil || fixture.speaker != nil {
                        liveWellContent(speaker: fixture.speaker, text: fixture.text, level: fixture.inputLevel ?? 0, silent: false)
                    } else if effectiveVisible {
                        LiveStripObserver(library: service.library, timeline: service.timeline, capture: service.capture)
                    } else {
                        liveWellContent(speaker: nil, text: nil, level: 0, silent: false)
                    }
                } else {
                    if effectiveVisible && fixture == nil {
                        PausedStripObserver(library: service.library)
                    } else {
                        Text(fixture?.text ?? "Open Live")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WellSurface(radius: JotTheme.Radius.group))
            .contentShape(RoundedRectangle(cornerRadius: JotTheme.Radius.group))
        }
        .buttonStyle(.plain)
        .help("Open Live")
        .accessibilityIdentifier("menu-live-strip")
    }

    private func liveWellContent(speaker: String?, text: String?, level: Int, silent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                if let speaker, !speaker.isEmpty {
                    Text("\(speaker) · Live")
                        .font(.caption2.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(JotTheme.speaker(0))
                        .lineLimit(1)
                } else {
                    Text("Live")
                        .font(.caption2.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                MenuLevelBars(level: level, silent: silent)
            }
            if let text, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Listening…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Conditional Attention Slot

    @ViewBuilder
    private var attentionSlot: some View {
        if !service.recoveryNotice.isEmpty {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Unsaved dictation")
                        .font(.caption.weight(.semibold))
                    Text(service.recoveryNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("dictation-recovery-notice")
                Spacer(minLength: 6)
                Button("Review") {
                    openSavedDictation()
                }
                .modifier(GlassPillButton())
                .controlSize(.small)
                .disabled(service.dictation.isActive || service.dictation.isPending)
                .accessibilityIdentifier("review-saved-dictation")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(JotTheme.Tint.selected), in: RoundedRectangle(cornerRadius: JotTheme.Radius.group))
        }
        if let pending = service.downloadPrompt {
            ModelDownloadPrompt(service: service, bytes: pending)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(WellSurface(radius: JotTheme.Radius.group))
        }
        if service.permissionsMissing {
            PermissionBanner(service: service)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(WellSurface(radius: JotTheme.Radius.group))
        }
        if !captureUnavailable && service.dictationRequested && !effectiveModelsDownloaded {
            let downloading = service.modelState == .preparing
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(downloading ? "Downloading models…" : "Speech models needed")
                    .font(.caption)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button("Download") { service.prepareModelsOnly() }
                    .modifier(GlassPillButton(prominent: true))
                    .controlSize(.small)
                    .disabled(downloading || isListening)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .modifier(WellSurface(radius: JotTheme.Radius.group))
            .accessibilityIdentifier("dictation-download-models")
        }
        if service.dictationRequested, let conflict = effectiveFnConflict {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Fn also \(conflict)")
                    .font(.caption)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button("Settings") { service.openKeyboardSettings() }
                    .modifier(GlassPillButton())
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .modifier(WellSurface(radius: JotTheme.Radius.group))
        }
        AppUpdateMenuLine(updater: delegate.updater) {
            delegate.openAction = { openWindow(id: "main") }
            delegate.showUpdates()
            dismiss()
        }
    }

    // MARK: - Paired Action Row

    private var actionRow: some View {
        HStack(spacing: 8) {
            meetingButton
            dictationButton
        }
    }

    @ViewBuilder
    private var meetingButton: some View {
        if activeMeetingTitle != nil {
            Button {
                guard !meetingWorking else { return }
                meetingWorking = true
                Task {
                    _ = try? await service.endMeeting()
                    meetingWorking = false
                }
            } label: {
                HStack(spacing: 6) {
                    Text(meetingWorking ? "Saving…" : "End")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let start = activeMeetingStart, isListening, !meetingWorking {
                        MenuElapsedLabel(startedAt: start, ticking: effectiveVisible)
                            .font(.caption.monospacedDigit())
                    }
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36)
                .modifier(InteractiveGlassSurface(tint: .red.opacity(JotTheme.Tint.selected), radius: JotTheme.Radius.group))
            }
            .buttonStyle(.plain)
            .disabled(meetingWorking || service.isQuitting)
            .help("End meeting and save transcript")
            .accessibilityIdentifier("end-meeting")
        } else {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    namingMeeting.toggle()
                }
                if namingMeeting {
                    meetingFieldFocused = true
                } else {
                    meetingDraft = ""
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Meeting")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Start")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36)
                .modifier(InteractiveGlassSurface(radius: JotTheme.Radius.group))
            }
            .buttonStyle(.plain)
            .disabled(captureUnavailable)
            .help("Start a named meeting. Ending saves Markdown to Documents/Jot Sessions.")
            .accessibilityIdentifier("start-meeting")
        }
    }

    private var dictationButton: some View {
        let enabled = service.dictationRequested
        return Button {
            if enabled {
                service.disableDictation()
            } else {
                Task { await service.enableDictation() }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Dictation")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if enabled {
                    Text(service.shortcut.displayName)
                        .font(.caption2.weight(.semibold).monospaced())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: JotTheme.Radius.badge))
                } else {
                    Text("Off")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36)
            .modifier(InteractiveGlassSurface(
                tint: enabled ? accent.opacity(JotTheme.Tint.selected) : .clear,
                radius: JotTheme.Radius.group
            ))
        }
        .buttonStyle(.plain)
        .disabled(captureUnavailable)
        .help("Hold \(service.shortcut.displayName) to dictate")
        .accessibilityValue(enabled ? "On" : "Off")
        .accessibilityIdentifier("menu-dictation-toggle")
    }

    private var meetingNameBar: some View {
        HStack(spacing: 6) {
            TextField("Meeting name", text: $meetingDraft)
                .textFieldStyle(.roundedBorder)
                .focused($meetingFieldFocused)
                .onSubmit { startMeeting() }
            Button("Start") { startMeeting() }
                .modifier(GlassPillButton(prominent: true))
                .controlSize(.small)
                .disabled(meetingDraft.trimmingCharacters(in: .whitespaces).isEmpty || meetingWorking || captureUnavailable)
            Button("Cancel") {
                namingMeeting = false
                meetingDraft = ""
            }
            .modifier(GlassPillButton())
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
    }

    private func startMeeting() {
        let title = meetingDraft.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        meetingWorking = true
        Task {
            await service.startMeeting(title)
            meetingWorking = false
            namingMeeting = false
            meetingDraft = ""
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button {
                openMainWindow()
            } label: {
                Label("Open Jot", systemImage: "arrow.up.forward")
            }
            .modifier(GlassPillButton())
            .accessibilityIdentifier("menu-open-jot")
            Spacer()
            Button(service.isQuitting ? "Quitting…" : "Quit") {
                NSApp.terminate(nil)
            }
            .modifier(GlassPillButton())
            .disabled(service.isQuitting)
            .accessibilityIdentifier("menu-quit")
        }
    }

    // MARK: - Navigation

    private func openMainWindow() {
        delegate.openAction = { openWindow(id: "main") }
        delegate.showWindow()
        dismiss()
    }

    private func openLiveWindow() {
        delegate.openAction = { openWindow(id: "main") }
        delegate.showLive()
        dismiss()
    }

    private func openSavedDictation() {
        delegate.openAction = { openWindow(id: "main") }
        service.showingSavedDictation = true
        delegate.showWindow()
        dismiss()
    }
}

// MARK: - Visibility-gated Leaf Observers

/// Observes `SessionLibrary`, `ListeningTimeline`, and `CaptureController` only while the flyout is visible.
private struct LiveStripObserver: View {
    @ObservedObject var library: SessionLibrary
    @ObservedObject var timeline: ListeningTimeline
    @ObservedObject var capture: CaptureController

    private var latest: Transcript? {
        guard let activeID = timeline.activeSessionID else { return nil }
        return library.recent.first { $0.sessionID == activeID }
    }

    private var speakerColor: Color {
        guard let row = latest, let speakerID = row.speakerID else { return .secondary }
        let hash = speakerID.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return JotTheme.speaker(abs(hash))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                if let label = latest?.speakerLabel, !label.isEmpty {
                    Text("\(label) · Live")
                        .font(.caption2.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(speakerColor)
                        .lineLimit(1)
                } else {
                    Text("Live")
                        .font(.caption2.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                MenuLevelBars(level: capture.inputLevel, silent: capture.inputIsSilent)
            }
            if let text = latest?.text, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Listening…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PausedStripObserver: View {
    @ObservedObject var library: SessionLibrary
    private static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var body: some View {
        let text: String = if let last = library.recent.first {
            "Last heard \(Self.formatter.localizedString(for: last.startedAt.addingTimeInterval(last.startSeconds), relativeTo: Date()))"
        } else {
            "Open Live"
        }
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MenuActiveMicSubtitle: View {
    @ObservedObject var capture: CaptureController
    var body: some View {
        Text(capture.inputName)
    }
}

private struct MenuMeetingSubtitle: View {
    let startedAt: Date
    let ticking: Bool
    var body: some View {
        if ticking {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text("\(LiveView.elapsed(since: startedAt, at: context.date)) · Recording")
                    .monospacedDigit()
            }
        } else {
            Text("Recording")
        }
    }
}

private struct MenuElapsedLabel: View {
    let startedAt: Date
    let ticking: Bool
    var body: some View {
        if ticking {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(LiveView.elapsed(since: startedAt, at: context.date))
            }
        } else {
            Text(LiveView.elapsed(since: startedAt, at: Date()))
        }
    }
}

/// Compact 5-bar input level indicator driven by `MicrophoneSignal` (0...`maxLevel`).
private struct MenuLevelBars: View {
    let level: Int
    let silent: Bool
    private static let weights: [Double] = [0.45, 0.85, 1.0, 0.72, 0.4]

    var body: some View {
        let normalized = min(1.0, max(0.0, Double(level) / Double(MicrophoneSignal.maxLevel)))
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<Self.weights.count, id: \.self) { index in
                let height = silent ? 2.0 : max(2.0, 2.0 + normalized * Self.weights[index] * 10.0)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(silent ? Color.orange : Color.green)
                    .frame(width: 2.2, height: height)
            }
        }
        .frame(height: 12)
        .animation(.easeOut(duration: 0.12), value: level)
        .accessibilityLabel("Microphone input level")
        .accessibilityValue("\(level) of \(MicrophoneSignal.maxLevel)")
    }
}

private struct MenuMicrophonePlaceholder: View {
    let name: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic").font(.callout).foregroundStyle(.secondary)
            Text(name).font(.callout).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            Text("Switch").font(.caption).foregroundStyle(.secondary)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .modifier(WellSurface(radius: JotTheme.Radius.group))
    }
}

private struct MenuMicrophoneRow: View {
    @ObservedObject var service: SpeechService
    @ObservedObject var capture: CaptureController
    var overrideName: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                Picker("Microphone", selection: Binding(
                    get: { capture.selectedInputUID },
                    set: { service.setInput(uid: $0) }
                )) {
                    Text("System Default (\(capture.systemDefaultInputName))").tag("")
                    ForEach(capture.inputRows) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "mic")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(overrideName ?? capture.inputName)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Text("Switch")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .modifier(WellSurface(radius: JotTheme.Radius.group))
                .contentShape(RoundedRectangle(cornerRadius: JotTheme.Radius.group))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(!service.canChangeInput)
            .accessibilityIdentifier("menu-microphone-picker")

            if capture.findingInput {
                Text("Checking microphones for sound…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if capture.inputIsSilent && service.ambientEnabled {
                Text("No input signal")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}
