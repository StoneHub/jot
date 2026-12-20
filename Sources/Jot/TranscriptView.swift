import SwiftUI
import AppKit
import JotCore
import JotService

/// The latest service notice at the bottom right of the content pane; it fades after six seconds unless a new one replaces it.
private struct NoticeToast: View {
    let notice: String
    @State private var visible = false
    private static let successWords = ["finished", "cleared", "deleted", "regrouped", "saved", "copied", "connected again"]
    private static let failureWords = ["fail", "could not", "error", "interrupted"]
    /// Green for a notice that reports something done, orange for everything else.
    private var success: Bool {
        let lower = notice.lowercased()
        return Self.successWords.contains { lower.contains($0) } && !Self.failureWords.contains { lower.contains($0) }
    }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(success ? Color.green : Color.orange).frame(width: 7, height: 7)
            Text(notice).font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .modifier(GlassSurface(radius: JotTheme.Radius.group))
        .frame(maxWidth: 440, alignment: .trailing)
        .opacity(visible && !notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(!visible)
        .task(id: notice) {
            guard !notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { visible = false; return }
            withAnimation(.easeOut(duration: 0.2)) { visible = true }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.4)) { visible = false }
        }
    }
}

struct TranscriptView: View {
    @Environment(\.jotAccent) private var accent
    @ObservedObject var service: SpeechService
    @ObservedObject var library: SessionLibrary
    @ObservedObject var setup: SetupFlow
    let delegate: JotDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var copiedID: String?
    @State private var showHistory = true
    @State private var confirmingClearDictations = false
    @AppStorage(JotDefaultsKey.historyTextView) private var historyTextView = true
    @State private var search = ""
    @State private var section = Section.live
    @State private var copyReset: Task<Void, Never>?

    private enum Section: String, CaseIterable {
        case live = "Live", dictations = "Dictations", sessions = "Sessions", people = "People", general = "General", providers = "Providers", vocabulary = "Vocabulary", models = "Models & updates", activity = "Activity", setup = "Setup"
        /// The six under the Settings heading, drawn quieter than the places where transcripts live.
        var isSetting: Bool { self == .general || self == .providers || self == .vocabulary || self == .models || self == .activity || self == .setup }
        /// Help for the page as a whole, behind the (i) beside its title.
        var info: String? {
            switch self {
            case .people: "Jot recognizes these voices in new sessions. Delete a person and their voice is forgotten."
            case .vocabulary: "Your spellings, every time you dictate. Original transcripts stay unchanged."
            default: nil
            }
        }
        var symbol: String {
            switch self {
            case .live: "dot.radiowaves.left.and.right"
            case .dictations: "text.alignleft"
            case .sessions: "rectangle.stack"
            case .people: "person.2"
            case .vocabulary: "character.book.closed"
            case .activity: "chart.xyaxis.line"
            case .general: "gearshape"
            case .providers: "server.rack"
            case .models: "square.stack.3d.up"
            case .setup: "checklist"
            }
        }
    }

    /// Below this window width the sidebar folds into a rail of icons, so the page keeps a readable width.
    private static let railBelowWidth: CGFloat = 720

    var body: some View {
        GeometryReader { window in
            let narrow = window.size.width < Self.railBelowWidth
            HStack(spacing: 14) {
                if narrow { rail } else { sidebar }
                VStack(alignment: .leading, spacing: 18) {
                    if narrow && (service.downloadPrompt != nil || service.permissionsMissing || !service.recoveryNotice.isEmpty) {
                        ScrollView {
                            ServiceGuidance(service: service, showRecoveryAction: true)
                                .padding(14)
                        }
                        .frame(maxHeight: window.size.height * 0.45)
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(GlassSurface(accent: JotTheme.Tint.panel))
                        .clipped()
                    }
                    // Live draws its own title row so the recording chips sit beside it.
                    if section != .live { titleRow }
                    switch section {
                    case .live: LiveView(service: service, library: library, timeline: service.timeline)
                    case .dictations: dictations
                    case .sessions: SessionsView(service: service, library: library, timeline: service.timeline, openLive: { section = .live })
                    case .people: PeopleView(speakers: service.speakers)
                    case .vocabulary: VocabularyView(service: service)
                    case .activity: activity
                    case .general: general
                    case .providers: ProvidersSettings(service: service)
                    case .models: models
                    case .setup: SetupView(service: service, library: library, flow: setup, close: { section = .live })
                    }
                }.padding(narrow ? 16 : 24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .modifier(GlassSurface())
                    .overlay(alignment: .bottomTrailing) { NoticeToast(notice: service.notice).padding(20) }
            }
            .padding(16)
        }
        .background(JotBackdrop())
        .tint(accent)
        .background(WindowAttachment(attach: delegate.attach))
        .onAppear { delegate.openAction = { openWindow(id: "main") }; showRequestedSetup() }
        .onDisappear { copyReset?.cancel() }
        .sheet(isPresented: $service.showingSavedDictation) { SavedDictationReview(service: service) }
        .onChange(of: library.historyRevision) { _, _ in copiedID = nil }
        // A fresh start opens Live; changing microphones leaves the current tab and selection alone. Setup stays on screen while its level check or trial dictation starts the microphone.
        .onChange(of: service.livePresentationRevision) { _, _ in if section != .setup { section = .live } }
        .onChange(of: setup.requested) { _, requested in if requested { showRequestedSetup() } }
        // Publishes its current value on appear too, so a request made before the window opened still lands.
        .onReceive(delegate.updater.$revealRequested) { requested in
            guard requested else { return }
            delegate.updater.revealRequested = false
            section = .models
        }
    }

    /// Launch and the Set Up Jot command ask for setup; the request waits until this window is open to show it.
    private func showRequestedSetup() {
        guard setup.requested else { return }
        setup.requested = false
        section = .setup
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    JotBrand().padding(.horizontal, 8)
                    ServiceControls(service: service)
                        .padding(JotTheme.Padding.card).modifier(GlassSurface(accent: JotTheme.Tint.panel))
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Section.allCases.filter { !$0.isSetting }, id: \.self) { item in navigationRow(item) }
                        Text("Settings").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                            .padding(.horizontal, 12).padding(.top, 10)
                        ForEach(Section.allCases.filter(\.isSetting), id: \.self) { item in navigationRow(item) }
                    }
                }.padding(.bottom, 8)
            }
            // Glass inside a scroll view still draws above the title bar unless the scroll view clips it.
            .clipped()
            ResourceReadoutView(readout: service.resourceReadout) { resources in
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CPU").font(.caption).foregroundStyle(.secondary)
                        Text(resources.cpuText).monospacedDigit()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Memory").font(.caption).foregroundStyle(.secondary)
                        Text(resources.memoryText).monospacedDigit()
                    }
                }
            }.padding(.horizontal, 8)
        }.padding(8).frame(width: 282)
    }

    /// The sidebar in a narrow window: Pause or Resume, then one icon per page. Guidance stays in the content pane.
    private var rail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 6) {
                PauseResumeButton(service: service, iconOnly: true).padding(.bottom, 8)
                ForEach(Section.allCases.filter { !$0.isSetting }, id: \.self) { item in railRow(item) }
                Divider().padding(.vertical, 6)
                ForEach(Section.allCases.filter(\.isSetting), id: \.self) { item in railRow(item) }
            }.padding(.vertical, 8)
        }
        .clipped()
        .frame(width: 48)
    }

    /// The title keeps its width first; the Dictations buttons drop their words when the row runs short.
    private var titleRow: some View {
        HStack {
            Text(section.rawValue).font(JotTheme.Display.pageTitle).lineLimit(1).layoutPriority(2)
            if let info = section.info { InfoButton(title: section.rawValue, detail: info) }
            Spacer(minLength: 8)
            if section == .dictations {
                ViewThatFits(in: .horizontal) {
                    dictationTools
                    dictationTools.labelStyle(.iconOnly)
                }.layoutPriority(1)
            } else if section == .providers {
                AudioOnDeviceBadge()
            }
        }
    }
    private var dictationTools: some View {
        HStack {
            Button("Open Dictations in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([JotPaths.directory.appendingPathComponent("transcripts.sqlite3")])
            }
            .labelStyle(.iconOnly)
            .accessibilityLabel("Open Dictations in Finder")
            .modifier(GlassButton())
            .help("Shows the transcript database. Quit Jot before moving its files to Trash.")
            Button("Clear", systemImage: "clear", role: .destructive) {
                confirmingClearDictations = true
            }.modifier(GlassButton()).help("Delete every saved dictation. Sessions are deleted from the Sessions tab.")
            Button(showHistory ? "Hide" : "Show", systemImage: showHistory ? "eye.slash" : "eye") { showHistory.toggle() }
                .modifier(GlassButton())
        }
        .confirmationDialog("Clear all dictations?", isPresented: $confirmingClearDictations, titleVisibility: .visible) {
            Button("Clear All Dictations", role: .destructive) {
                Task {
                    do { try await service.clearHistory(); search = ""; copiedID = nil }
                    catch { service.notice = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every saved dictation and any unrecovered dictation text. Sessions are not affected.")
        }
    }
    private func navigationRow(_ item: Section) -> some View {
        Button { section = item } label: {
            HStack(spacing: 8) {
                Label(item.rawValue, systemImage: item.symbol)
                    .font(item.isSetting ? .callout.weight(section == item ? .semibold : .regular) : .body.weight(section == item ? .semibold : .regular))
                    .foregroundStyle(item.isSetting && section != item ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
                if item == .live && service.ambientEnabled { Circle().fill(.red).frame(width: 8, height: 8).accessibilityLabel("Recording") }
                if item == .models { AppUpdateDot(updater: delegate.updater, size: 8) }
                if let count = count(item) { countPill(count) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, item.isSetting ? 8 : 12)
            .contentShape(RoundedRectangle(cornerRadius: JotTheme.Radius.panel))
            .modifier(NavigationSurface(selected: section == item))
        }.buttonStyle(.plain)
        .accessibilityIdentifier("nav-\(item.rawValue.lowercased())")
    }
    /// A page's icon alone; its name shows on hover and to VoiceOver.
    private func railRow(_ item: Section) -> some View {
        Button { section = item } label: {
            Image(systemName: item.symbol)
                .font(.body.weight(section == item ? .semibold : .regular))
                .foregroundStyle(item.isSetting && section != item ? Color.secondary : Color.primary)
                .frame(width: 40, height: item.isSetting ? 32 : 38)
                .overlay(alignment: .topTrailing) {
                    if item == .live && service.ambientEnabled { Circle().fill(.red).frame(width: 7, height: 7).padding(4) }
                    if item == .models { AppUpdateDot(updater: delegate.updater, size: 7).padding(4) }
                }
                .contentShape(RoundedRectangle(cornerRadius: JotTheme.Radius.group))
                .modifier(NavigationSurface(selected: section == item))
        }
        .buttonStyle(.plain)
        .help(item.rawValue)
        .accessibilityLabel(item.rawValue)
        .accessibilityValue(railValue(item))
    }
    private func railValue(_ item: Section) -> String {
        if item == .live && service.ambientEnabled { return "Recording" }
        return count(item).map { $0.formatted() } ?? ""
    }
    private func count(_ item: Section) -> Int? {
        switch item {
        case .dictations: library.dictationCount
        case .sessions: library.sessions.count
        default: nil
        }
    }
    private func countPill(_ count: Int) -> some View {
        Text(count, format: .number).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 2).background(.quaternary.opacity(0.5), in: Capsule())
    }

    private var dictations: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Search dictations", text: $search)
                .textFieldStyle(.roundedBorder)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: search) { _, value in library.searchHistory(value) }
            if showHistory {
                HStack {
                    Picker("Dictations view", selection: $historyTextView) {
                        Text("Text").tag(true)
                        Text("Cards").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                        .accessibilityLabel("Dictations view")
                    if historyTextView {
                        InfoButton(title: "Text view", detail: "Oldest to newest. Drag to highlight, then ⌘C. ⌘A selects all loaded text. New updates wait while text is selected.")
                    }
                }
            }
            if !showHistory {
                empty("Dictations hidden", symbol: "eye.slash")
            } else if library.history.isEmpty {
                empty(search.isEmpty ? "No dictations yet" : "No matches", symbol: "text.alignleft")
            } else if historyTextView {
                SelectableHistory(transcripts: library.history, search: search)
                    .id(library.historyRevision)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if library.hasMoreHistory {
                    HStack {
                        Spacer()
                        Button("Load more") { library.loadMoreHistory() }
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(library.history) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Button { copy(item) } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            Text(TranscriptExport.historyName(item)).font(.caption.weight(.medium))
                                            Spacer()
                                            Text(item.startedAt.addingTimeInterval(item.startSeconds), format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                            Image(systemName: copiedID == item.id ? "checkmark" : "doc.on.doc").foregroundStyle(copiedID == item.id ? .green : .secondary)
                                        }
                                        Text(item.text).font(.body).multilineTextAlignment(.leading).foregroundStyle(.primary)
                                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain).help(copiedID == item.id ? "Copied" : "Copy transcript")
                                    .accessibilityLabel("Copy \(item.mode) transcript")
                                    .accessibilityValue(copiedID == item.id ? "Copied" : item.text)
                                HStack {
                                    Spacer()
                                    Button("Delete transcript", systemImage: "trash", role: .destructive) {
                                        Task {
                                            do { try await service.deleteHistoryCard(item) }
                                            catch { service.notice = error.localizedDescription }
                                        }
                                    }.labelStyle(.iconOnly).buttonStyle(.plain).help("Delete this transcript")
                                }
                            }.padding(JotTheme.Padding.row).modifier(WellSurface())
                        }
                        if library.hasMoreHistory {
                            Button("Load more") { library.loadMoreHistory() }.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }

    private func copy(_ item: Transcript) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(item.text, forType: .string) else { service.notice = "Could not copy transcript."; return }
        copiedID = item.id
        copyReset?.cancel()
        copyReset = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { copiedID = nil }
        }
    }
    private func empty(_ title: String, symbol: String) -> some View {
        VStack(spacing: 12) { Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary); Text(title).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
