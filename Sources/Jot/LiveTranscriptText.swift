import AppKit
import JotCore
import JotService
import QuartzCore
import SwiftUI

/// Native selectable text that marks a cleanup replacement with an accent wash
/// behind the line plus a snapshot crossfade, so a small wording change is still
/// visible from the corner of the eye. Appends remain immediate and unmarked.
/// Selecting is `LiveSelection`'s: one selection for the whole feed, so a drag runs across rows.
struct LiveTranscriptText: NSViewRepresentable {
    let text: String
    let cleanupRevision: Int
    let row: String
    let selection: LiveSelection
    var size = JotTheme.Display.liveEarlier
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Coordinator { Coordinator() }
    private var font: NSFont { .systemFont(ofSize: size, weight: size > JotTheme.Display.liveEarlier ? .semibold : .regular) }

    func makeNSView(context: Context) -> LiveRowTextView {
        let view = LiveRowTextView(frame: .zero)
        view.isEditable = false; view.isSelectable = true; view.isRichText = false
        view.drawsBackground = false; view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.isHorizontallyResizable = false; view.isVerticallyResizable = false
        view.textColor = .labelColor
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.wantsLayer = true
        view.layer?.cornerRadius = 4
        view.setAccessibilityLabel("Live transcript")
        context.coordinator.textView = view
        return view
    }

    func updateNSView(_ view: LiveRowTextView, context: Context) {
        context.coordinator.receive(text, font: font, revision: cleanupRevision, reduceMotion: reduceMotion)
        // After the text, so the selection is painted on the words now shown.
        if view.row != row { view.selection?.detach(view) }
        view.row = row; view.selection = selection
        selection.attach(view)
    }

    static func dismantleNSView(_ view: LiveRowTextView, coordinator: Coordinator) {
        view.selection?.detach(view)
    }

    /// The height the words need at a width, worked out apart from the view: SwiftUI asks about widths it never places,
    /// so the view's own layout follows only the width it is given (`LiveRowTextView.setFrameSize`).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: LiveRowTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: max(17, context.coordinator.height(of: text, font: font, width: width)))
    }

    @MainActor
    final class Coordinator {
        weak var textView: NSTextView?
        private var revision: Int?
        private var font: NSFont?
        private let storage = NSTextStorage(), layout = NSLayoutManager(), container = NSTextContainer(size: .zero)

        init() {
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
        }

        func height(of text: String, font: NSFont, width: CGFloat) -> CGFloat {
            storage.setAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            return ceil(layout.usedRect(for: container).height)
        }

        /// Live holds the feed still while text is selected, so new text never arrives under a selection.
        func receive(_ text: String, font nextFont: NSFont, revision nextRevision: Int, reduceMotion: Bool) {
            guard let view = textView else { return }
            let animate = revision != nil && revision != nextRevision && !view.string.isEmpty && view.string != text && !reduceMotion
            revision = nextRevision
            guard view.string != text || font != nextFont else { return }
            if animate {
                let transition = CATransition()
                transition.type = .fade; transition.duration = 0.28
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                view.layer?.add(transition, forKey: "phrase-cleanup")
                // The wording often barely changes, so the crossfade alone reads as a
                // flicker. An accent wash that lingers past it catches peripheral vision.
                if let layer = view.layer {
                    let wash = CABasicAnimation(keyPath: "backgroundColor")
                    wash.fromValue = JotAccent.current.nsColor.withAlphaComponent(0.32).cgColor
                    wash.toValue = NSColor.clear.cgColor
                    wash.duration = 1.1
                    wash.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(wash, forKey: "phrase-cleanup-wash")
                }
            }
            if view.string != text { view.string = text }
            // After the words, and for all of them: new text takes the first character's font, which for an emoji or a script
            // the system font lacks is a substitute, and the row would then wrap differently from its measured height.
            font = nextFont; view.font = nextFont
            view.invalidateIntrinsicContentSize()
        }
    }
}

/// One row's text. It hands the mouse, Copy and Select All to the feed's selection and paints its share of it.
/// AppKit's own selection stays empty: it cannot leave the view, and it turns grey in every row but the focused one.
final class LiveRowTextView: NSTextView {
    weak var selection: LiveSelection?
    var row = ""

    /// Wraps to the width the row is given, whatever widths SwiftUI asked about before placing it.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let textContainer, newSize.width > 0, textContainer.containerSize.width != newSize.width else { return }
        textContainer.containerSize = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let selection else { return super.mouseDown(with: event) }
        selection.track(from: self, with: event)
    }

    /// The feed's selection, or AppKit's own when the keyboard made one inside this row.
    override func copy(_ sender: Any?) {
        if let selection, selection.text != nil { selection.copy() } else { super.copy(sender) }
    }
    override func selectAll(_ sender: Any?) { selection?.selectAll() }
    override func cancelOperation(_ sender: Any?) { selection?.clear() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return selection?.text != nil || selectedRange().length > 0
        case #selector(selectAll(_:)): return selection != nil
        default: return super.validateUserInterfaceItem(item)
        }
    }

    /// AppKit's menu acts on its own, empty selection, so this one offers what works here.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "").target = self
        return menu
    }

    /// The UTF-16 length of the text shown.
    var length: Int { (string as NSString).length }

    /// The part of this row the feed's selection covers, as the system's selection color behind the words.
    private(set) var painted: NSRange?
    func paint(_ range: NSRange?) {
        guard let layoutManager else { return }
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        painted = range.flatMap { NSIntersectionRange($0, NSRange(location: 0, length: length)) }.flatMap { $0.length > 0 ? $0 : nil }
        if let painted { layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, forCharacterRange: painted) }
    }

    /// Where a point in the window falls in this row's text. Above the row is its start and below is its end, so a drag through the gap between rows lands on an edge.
    /// A word or paragraph granularity returns the whole unit under the point.
    func mark(row index: Int, at windowPoint: NSPoint, granularity: NSSelectionGranularity) -> FeedSelection.Mark {
        let point = convert(windowPoint, from: nil)
        if point.y < bounds.minY { return .init(row: index, offset: 0) }
        if point.y > bounds.maxY { return .init(row: index, offset: length) }
        let offset = min(max(0, characterIndexForInsertion(at: point)), length)
        guard granularity != .selectByCharacter, length > 0 else { return .init(row: index, offset: offset) }
        // A double-click selects the word under the pointer, not the one the nearest gap belongs to.
        var under = offset
        if let layoutManager, let textContainer {
            under = layoutManager.characterIndex(for: NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y),
                                                 in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        }
        let unit = selectionRange(forProposedRange: NSRange(location: min(under, length - 1), length: 0), granularity: granularity)
        return .init(row: index, lower: unit.location, upper: NSMaxRange(unit))
    }
}

/// The one selection of the Live feed. Each row is its own text view, and AppKit's selection stops at a view's edge;
/// this follows the drag across rows, tells each row what to paint, scrolls the feed when the drag leaves it, and copies the words.
@MainActor
final class LiveSelection: ObservableObject {
    /// True during a drag and while text is selected. Live holds the feed still meanwhile, so the offsets keep pointing at the same words.
    @Published private(set) var holdsFeed = false
    /// Where Copy puts the words. The window checks give it a clipboard of their own.
    var pasteboard = NSPasteboard.general

    private var rows: [Transcript] = []
    private var index: [String: Int] = [:]
    private var selection: FeedSelection?
    private var tracking = false
    private var granularity = NSSelectionGranularity.selectByCharacter
    private var views: [String: WeakRow] = [:]
    private weak var window: NSWindow?
    private var keyMonitor: Any?
    private struct WeakRow { weak var view: LiveRowTextView? }

    /// The rows on screen, in order. A different feed ends the selection: its offsets belonged to the old one.
    func show(_ shown: [Transcript]) {
        guard shown != rows else { return }
        let sameWords = shown.count == rows.count && zip(shown, rows).allSatisfy { $0.id == $1.id && $0.text == $1.text }
        rows = shown
        index = Dictionary(shown.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !sameWords, selection != nil else { return }
        // Its offsets must not be painted on the new rows. This runs while SwiftUI builds the feed, so the published change waits for the next turn.
        selection = nil
        Task { @MainActor in self.changed() }
    }

    func attach(_ view: LiveRowTextView) {
        views[view.row] = WeakRow(view: view)
        paint(view)
    }

    func detach(_ view: LiveRowTextView) {
        if views[view.row]?.view === view { views[view.row] = nil }
        // The feed left the screen: let go, which also stops watching the keys. SwiftUI is mid-update here, so on the next turn.
        if views.isEmpty { Task { @MainActor in if self.views.isEmpty { self.clear() } } }
    }

    /// The selected words, one line per row; nil when nothing is selected.
    var text: String? {
        guard let selection else { return nil }
        let text = selection.text(in: rows.map(\.text))
        return text.isEmpty ? nil : text
    }

    func copy() {
        guard let text else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func selectAll() {
        guard let last = rows.last else { return }
        selection = FeedSelection(anchor: .init(row: 0, offset: 0), focus: .init(row: rows.count - 1, offset: (last.text as NSString).length))
        changed()
    }

    func clear() {
        guard selection != nil || holdsFeed else { return }
        selection = nil
        changed()
    }

    /// Follows one press from mouse down to mouse up. It runs its own event loop, as AppKit's text selection does, so the drag
    /// carries on when the pointer leaves the row and when scrolling takes the row out of the feed.
    func track(from view: LiveRowTextView, with event: NSEvent) {
        guard let window = view.window, let row = index[view.row] else { return }
        self.window = window
        window.makeFirstResponder(view)
        granularity = event.clickCount >= 3 ? .selectByParagraph : event.clickCount == 2 ? .selectByWord : .selectByCharacter
        let mark = view.mark(row: row, at: event.locationInWindow, granularity: granularity)
        if event.modifierFlags.contains(.shift), var extended = selection, !extended.isEmpty {
            extended.focus = mark
            selection = extended
        } else {
            selection = FeedSelection(anchor: mark, focus: mark)
        }
        tracking = true
        changed()
        defer { tracking = false; changed() }
        let clip = view.enclosingScrollView?.contentView
        var last = event
        while true {
            // No event within the wait is the tick that keeps the feed scrolling while the pointer rests outside it.
            let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 0.05),
                                        inMode: .eventTracking, dequeue: true)
            if next?.type == .leftMouseUp { break }
            if let next { last = next; clip?.autoscroll(with: next) } else if last === event || clip?.autoscroll(with: last) != true { continue }
            guard let mark = self.mark(at: last.locationInWindow), selection?.focus != mark else { continue }
            selection?.focus = mark
            changed()
        }
    }

    /// The row under a point in the window, or the nearest one above it, and where in its text the point falls.
    private func mark(at point: NSPoint) -> FeedSelection.Mark? {
        // Window coordinates grow upward, so the higher frame is the earlier row.
        let framed = views.values.compactMap { box -> (LiveRowTextView, NSRect)? in
            guard let view = box.view, view.window != nil else { return nil }
            return (view, view.convert(view.bounds, to: nil))
        }.sorted { $0.1.maxY > $1.1.maxY }
        guard let hit = framed.first(where: { point.y >= $0.1.minY }) ?? framed.last, let row = index[hit.0.row] else { return nil }
        return hit.0.mark(row: row, at: point, granularity: granularity)
    }

    private func changed() {
        // A drag that ends covering no words, such as from the end of one row into the gap below it, holds nothing.
        let holds = tracking || text != nil
        if !holds { selection = nil }
        if holds != holdsFeed { holdsFeed = holds }
        for (row, box) in views {
            if let view = box.view { paint(view) } else { views[row] = nil }
        }
        watchKeys(holds)
    }

    private func paint(_ view: LiveRowTextView) {
        let range = index[view.row].flatMap { selection?.range(inRow: $0, length: view.length) }
        view.paint(range.map { NSRange(location: $0.lowerBound, length: $0.count) })
    }

    /// Scrolling can take the focused row out of the feed, and the window then has no view to send Copy or Escape to. While text is selected, ⌘C in that state copies it and Escape lets it go.
    private func watchKeys(_ watch: Bool) {
        if !watch, let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        guard watch, keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let copy = flags == .command && event.charactersIgnoringModifiers == "c", escape = flags.isEmpty && event.keyCode == 53
            guard copy || escape else { return event }
            let number = event.windowNumber
            // Local monitors run on the main thread.
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let window = self.window, window.windowNumber == number, window.firstResponder === window, self.text != nil else { return false }
                if copy { self.copy() } else { self.clear() }
                return true
            }
            return handled ? nil : event
        }
    }
}
