import SwiftUI
import AppKit
import JotCore
import JotService

/// The session being recorded, oldest row at the top and the newest at the bottom. While it records, the newest line is large and the earlier
/// ones step back, and a rail beside the feed shows each speaker's share of the talking. Idle, it shows the tail of the last session with the same start controls.
struct LiveView: View {
    @Environment(\.jotAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var service: SpeechService
    @ObservedObject var library: SessionLibrary
    @ObservedObject var timeline: ListeningTimeline
    @State private var rows: [Transcript] = []
    @State private var labelTarget: Transcript?
    @State private var labelDraft = ""
    @State private var naming = false
    @State private var renaming = false
    @State private var titleDraft = ""
    @State private var working = false
    @State private var isVisible = false
    /// The text selected in the feed. While it holds any, the feed stays as it is.
    @StateObject private var selection = LiveSelection()
    @State private var displayedCleanupRevision = 0
    /// The feed revision on screen; it changes whenever the feed's text does.
    @State private var displayedRevision = 0
    /// True while the feed is scrolled to its end; new rows then keep the end in view, a reader who scrolled up is left alone.
    @State private var pinned = true
    /// Set by Clear: lines up to this moment stay in the session but are hidden here.
    @State private var clearedThrough: Date?
    /// Lines from sessions Live showed before this one, so a pause and resume keeps them on screen until Clear. Sessions keeps every line either way.
    @State private var earlier: [Transcript] = []
    @State private var copied = false
    /// True when the page is wide enough for the speaker rail beside the feed.
    @State private var wide = false

    private var running: Bool { service.ambientEnabled }
    /// The recording session, or the newest saved one while idle.
    private var shownID: String? { running || service.meetingTitle != nil ? timeline.activeSessionID : library.sessions.first?.sessionID }
    private var speakerCount: Int { Set(rows.compactMap(\.speakerID).filter { $0 != "overlap" }).count }
    private var recognized: [String] {
        var names: [String] = []
        for name in rows.compactMap(\.speakerLabel) where !name.isEmpty && !names.contains(name) { names.append(name) }
        return names
    }
    /// Follow text replacements too, including equal-length edits and changes above the last row: the revision covers new and cleaned text, the count covers Clear and Show all.
    private var feedKey: [Int] { [displayedRevision, shown.count] }
    private var everything: [Transcript] { earlier.filter { $0.sessionID != shownID } + rows }
    private var shown: [Transcript] {
        guard let clearedThrough else { return everything }
        return everything.filter { $0.startedAt.addingTimeInterval($0.startSeconds) > clearedThrough }
    }
    private var active: Bool { running || service.meetingTitle != nil }
    /// Who has spoken in the session on screen, for the rail.
    /// Clear does not change it: the shares are the whole session's.
    private var speakers: [SpeakerShare] { SpeakerShare.shares(rows) }
    private var showsRail: Bool { active && wide && !speakers.isEmpty }
    /// One color per speaker by order of first appearance, this session's speakers first, so neither Clear nor an earlier session above recolors them.
    private var colors: [String: Color] {
        Dictionary(uniqueKeysWithValues: SpeakerShare.shares(rows + earlier).map { ($0.id, JotTheme.speaker($0.slot)) })
    }
    /// The newest line stands out only while the reader is following along: recording, at the end of the feed, nothing selected.
    private var following: Bool { active && pinned && !selection.holdsFeed }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if running || service.meetingTitle != nil {
                HStack(alignment: .top, spacing: 20) {
                    if shown.isEmpty && clearedThrough != nil {
                        Text("Cleared. New lines appear here.").font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        feed(shown)
                    }
                    if showsRail { rail }
                }
            } else {
                Text("Not listening").font(.callout).foregroundStyle(.secondary)
                idleHint
                if !shown.isEmpty {
                    Text("Last session").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    feed(shown)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WindowVisibility { isVisible = $0 })
        .onGeometryChange(for: Bool.self) { $0.size.width >= 640 } action: { wide = $0 }
        .onAppear(perform: showFeed)
        .onChange(of: shownID) { old, new in keepEarlier(leaving: old, for: new); showFeed() }
        .onChange(of: timeline.activeSessionID) { _, _ in clearedThrough = nil }
        .onChange(of: library.live.revision) { _, _ in refresh() }
        .onChange(of: library.historyRevision) { _, _ in selection.clear(); labelTarget = nil; earlier = []; refresh() }
        .onChange(of: selection.holdsFeed) { _, held in if !held { refresh() } }
        .sheet(item: $labelTarget) { target in
            SpeakerNameSheet(transcript: target, service: service, draft: $labelDraft,
                onSave: { refresh(); labelTarget = nil },
                onCancel: { labelTarget = nil })
        }
    }

    /// One row while it fits; in a narrow window the buttons move under the title and chips.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                status.layoutPriority(1)
                Spacer()
                clearButton
                tools
            }
            VStack(alignment: .leading, spacing: 10) {
                status
                HStack(spacing: 10) {
                    clearButton
                    tools
                }
            }
        }
    }

    private var status: some View {
        HStack(spacing: 10) {
            Text("Live").font(JotTheme.Display.pageTitle).lineLimit(1)
            if let title = service.meetingTitle, !running {
                chip("\(title) · Paused")
            } else if running {
                if isVisible {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        chip("\(service.meetingTitle ?? "Listening") · \(Self.elapsed(since: timeline.sessionStarted, at: context.date))", color: .red, dot: true)
                    }
                } else {
                    chip(service.meetingTitle ?? "Listening", color: .red, dot: true)
                }
                if showsRail {
                    // The rail names the speakers.
                } else if speakerCount > 0 { chip("\(speakerCount) speaker\(speakerCount == 1 ? "" : "s")") }
                if !showsRail, !recognized.isEmpty { chip("recognized \(recognized.joined(separator: ", "))", color: .green, dot: true) }
            }
        }
    }

    /// Paused with nothing to show, the page says what comes next instead of staying blank.
    @ViewBuilder private var idleHint: some View {
        if !service.modelsDownloaded {
            VStack(alignment: .leading, spacing: 10) {
                Text("Jot needs its speech models before it can listen or dictate. They download once, about \(ModelCache.formatted(service.expectedModelBytes)), then everything runs on this Mac.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(service.modelState == .preparing ? "Downloading…" : "Download models") { service.prepareModelsOnly() }
                    .modifier(PrimaryGlassButton()).disabled(service.modelState == .preparing || service.ambientEnabled)
                    .accessibilityIdentifier("live-download-models")
            }.frame(maxWidth: 520, alignment: .leading)
        } else if shown.isEmpty {
            Text(service.dictationRequested
                 ? "Choose Resume to transcribe what the microphone hears, or hold \(service.shortcut.displayName) to dictate into any app."
                 : "Choose Resume to transcribe what the microphone hears. Lines appear here as you speak.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 520, alignment: .leading)
        }
    }

    /// Clear hides what is on screen. Sessions keeps every line, so nothing is deleted here.
    @ViewBuilder private var clearButton: some View {
        if clearedThrough != nil {
            Button("Show all") { clearedThrough = nil }.modifier(GlassButton())
                .help("Show the lines Clear hid.").accessibilityIdentifier("live-show-all")
        } else if !shown.isEmpty && !renaming && !naming {
            Button(copied ? "Copied" : "Copy all", action: copyAll).modifier(GlassButton())
                .help("Copy every line on screen, with speakers and times.").accessibilityIdentifier("live-copy-all")
            Button("Clear") { selection.clear(); earlier = []; clearedThrough = shown.last.map { $0.startedAt.addingTimeInterval($0.startSeconds) } }
                .modifier(GlassButton())
                .help("Hide what is on screen. Sessions keeps every line.").accessibilityIdentifier("live-clear")
        }
    }

    @ViewBuilder private var tools: some View {
        if renaming {
            TextField("Meeting name", text: $titleDraft).textFieldStyle(.roundedBorder).frame(minWidth: 120, idealWidth: 220, maxWidth: 220).onSubmit(commitRename)
            Button("Save", action: commitRename).modifier(PrimaryGlassButton()).disabled(titleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") { renaming = false }.modifier(GlassButton())
        } else if service.meetingTitle != nil {
            Button("Rename") { titleDraft = service.meetingTitle ?? ""; renaming = true }.modifier(GlassButton())
            Button(working ? "Saving…" : "End meeting") {
                working = true
                Task { _ = try? await service.endMeeting(); working = false }
            }.modifier(PrimaryGlassButton()).tint(.red).disabled(working).accessibilityIdentifier("live-end-meeting")
        } else if running {
            Button("Pause") { service.pause() }.modifier(GlassButton()).accessibilityIdentifier("live-stop")
        } else if naming {
            TextField("Meeting name", text: $titleDraft).textFieldStyle(.roundedBorder).frame(minWidth: 120, idealWidth: 220, maxWidth: 220).onSubmit(startMeeting)
            Button("Start", action: startMeeting).modifier(PrimaryGlassButton())
                .disabled(titleDraft.trimmingCharacters(in: .whitespaces).isEmpty || working)
            Button("Cancel") { naming = false; titleDraft = "" }.modifier(GlassButton())
        } else {
            Button("Start meeting") { titleDraft = ""; naming = true }.modifier(PrimaryGlassButton()).accessibilityIdentifier("live-start-meeting")
            Button("Resume") { service.prepare() }.modifier(PrimaryGlassButton()).disabled(service.isTransitioning)
        }
    }

    private func feed(_ rows: [Transcript]) -> some View {
        selection.show(rows)
        let colors = colors, following = following
        let newest = active ? rows.last.flatMap { $0.sessionID == shownID ? $0.id : nil } : nil
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0, rows[index - 1].sessionID != row.sessionID { sessionBreak(after: rows[index - 1]) }
                            line(row, color: SpeakerShare.key(row).flatMap { colors[$0] }, now: row.id == newest)
                                // Earlier lines step back, the last two less than the rest.
                                .opacity(following && newest != nil && row.id != newest ? (rows.count - 1 - index <= 2 ? 0.62 : 0.45) : 1)
                                .id(row.id)
                        }
                    }
                    // A short feed starts under the header; a full one keeps its end in view.
                    .frame(maxWidth: 820, minHeight: max(0, viewport.size.height - 8), alignment: .topLeading).padding(.vertical, 4)
                    // A click between rows or beside them lets the selection go; the rows and name chips take their own clicks first.
                    .contentShape(Rectangle()).onTapGesture { selection.clear() }
                    .background(GeometryReader { content in
                        Color.clear.preference(key: FeedEndKey.self, value: content.frame(in: .named("feed")).maxY)
                    })
                }
                .coordinateSpace(name: "feed")
                .defaultScrollAnchor(.bottom)
                .onPreferenceChange(FeedEndKey.self) { end in pinned = end <= viewport.size.height + 48 }
                .onChange(of: feedKey) { _, _ in if pinned, let last = rows.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    /// The speaker and time over the words. `now` is the line being added to: large, so it reads from across a room.
    private func line(_ row: Transcript, color: Color?, now: Bool) -> some View {
        VStack(alignment: .leading, spacing: now ? 6 : 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                speakerChip(row, color: color, now: now)
                Text(row.startedAt.addingTimeInterval(row.startSeconds), format: .dateTime.hour().minute())
                    .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
            LiveTranscriptText(text: row.text, cleanupRevision: displayedCleanupRevision, row: row.id, selection: selection,
                               size: now ? JotTheme.Display.liveNow : JotTheme.Display.liveEarlier)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.top, now ? 18 : 0)
    }

    /// Each speaker of this session with a share of the talking; the ring marks who spoke last. A name opens the naming sheet.
    private var rail: some View {
        let colors = colors, last = rows.last.flatMap(SpeakerShare.key)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Speakers").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(speakers) { speaker in
                let color = colors[speaker.id] ?? accent
                Button {
                    guard let row = rows.last(where: { SpeakerShare.key($0) == speaker.id }) else { return }
                    labelDraft = row.speakerLabel ?? ""; labelTarget = row
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            ZStack {
                                Circle().fill(color.opacity(speaker.id == last ? 0.25 : 0))
                                Circle().fill(color).frame(width: 8, height: 8)
                            }.frame(width: 15, height: 15)
                            Text(speaker.name).font(.callout.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(speaker.share, format: .percent.precision(.fractionLength(0)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        GeometryReader { bar in
                            Capsule().fill(Color.primary.opacity(JotTheme.Tint.chip))
                                .overlay(alignment: .leading) { Capsule().fill(color).frame(width: max(4, bar.size.width * speaker.share)) }
                        }.frame(height: 4)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Name or rename this speaker")
                .accessibilityLabel("\(speaker.name), \(Int((speaker.share * 100).rounded())) percent of the talking")
            }
        }
        .frame(width: 196, alignment: .leading)
        .padding(JotTheme.Padding.row)
        .modifier(GlassSurface(accent: JotTheme.Tint.card, radius: JotTheme.Radius.card))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: speakers)
        .accessibilityIdentifier("live-speaker-rail")
    }

    /// Marks where a pause ended one session and the next began.
    private func sessionBreak(after row: Transcript) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(.secondary.opacity(0.3)).frame(height: 1)
            Text("Paused \(row.startedAt.addingTimeInterval(row.endSeconds).formatted(.dateTime.hour().minute()))")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).fixedSize()
            Rectangle().fill(.secondary.opacity(0.3)).frame(height: 1)
        }.padding(.vertical, 2).accessibilityIdentifier("live-session-break")
    }

    /// The name in the speaker's color; every name opens the naming sheet. One still waiting on a name asks for it in a dashed pill,
    /// on the newest line only while recording, so the question is asked once and not down the whole feed.
    @ViewBuilder private func speakerChip(_ row: Transcript, color: Color?, now: Bool) -> some View {
        let accent = color ?? accent
        if let speaker = row.speakerID, speaker != "overlap" {
            let named = !(row.speakerLabel ?? "").isEmpty
            Button { labelDraft = row.speakerLabel ?? ""; labelTarget = row } label: {
                let pill = !named && (now || !active)
                Text(pill ? "\(TranscriptExport.speakerName(row)) · name?" : TranscriptExport.speakerName(row))
                    .font((now ? Font.subheadline : .caption).weight(.semibold)).lineLimit(1)
                    .padding(.horizontal, pill ? 9 : 0).padding(.vertical, pill ? 3 : 0)
                    .foregroundStyle(accent)
                    .background(accent.opacity(pill ? 0.12 : 0), in: Capsule())
                    .overlay(Capsule().strokeBorder(accent.opacity(pill ? 0.7 : 0), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            }.buttonStyle(.plain).help(named ? "Rename this speaker" : "Name this speaker")
        } else {
            Text(TranscriptExport.historyName(row)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    private func chip(_ text: String, color: Color? = nil, dot: Bool = false) -> some View {
        HStack(spacing: 6) {
            if dot { Circle().fill(color ?? .secondary).frame(width: 7, height: 7) }
            Text(text).font(.caption.weight(.medium).monospacedDigit()).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .foregroundStyle(color ?? Color.primary)
        .background((color ?? Color.primary).opacity(color == nil ? 0.08 : 0.16), in: Capsule())
    }

    /// Keeps the session Live is leaving on screen above the next one; the newest few hundred lines only.
    private func keepEarlier(leaving old: String?, for new: String?) {
        guard let old, old != new else { return }
        let leaving = rows.filter { $0.sessionID == old }
        var seen = Set<String>()
        earlier = (earlier + leaving)
            .filter { $0.sessionID != new && seen.insert($0.id).inserted }
            .sorted { $0.startedAt.addingTimeInterval($0.startSeconds) < $1.startedAt.addingTimeInterval($1.startSeconds) }
            .suffix(400).map { $0 }
    }

    private func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.plainText(shown), forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }

    /// One line per row: time, speaker, text, the way a person would paste a conversation.
    static func plainText(_ rows: [Transcript]) -> String {
        rows.map { row in
            let time = row.startedAt.addingTimeInterval(row.startSeconds).formatted(.dateTime.hour().minute())
            return "[\(time)] \(TranscriptExport.historyName(row)): \(row.text)"
        }.joined(separator: "\n")
    }

    /// Reads a session only when Live switches to it; after that the feed keeps itself current.
    private func showFeed() {
        library.showLive(shownID)
        refresh()
    }

    /// Copies the feed unless text is selected, so a selection holds still until it is released.
    private func refresh() {
        guard !selection.holdsFeed else { return }
        displayedCleanupRevision = library.live.cleanupRevision
        displayedRevision = library.live.revision
        rows = library.live.paragraphs
    }
    private func commitRename() {
        service.renameMeeting(titleDraft); renaming = false
    }
    private func startMeeting() {
        let title = titleDraft.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        working = true
        Task { await service.startMeeting(title); working = false; naming = false; titleDraft = "" }
    }

    static func elapsed(since start: Date, at now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct FeedEndKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
