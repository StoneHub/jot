import AppKit
import JotCore
@testable import JotService
import SwiftUI

/// Drags across the rows of the real LiveView with synthetic mouse events sent to its window; the pointer itself does not move.
/// The rows come from a scratch store in the isolated home, and Copy goes to a clipboard of the check's own.
@MainActor
enum LiveSelectionChecks {
    enum Failure: Error { case failed(String) }
    @MainActor final class Flag { var set = false }

    static func run(_ service: SpeechService) async throws {
        func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            guard condition else { throw Failure.failed(message()) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jot-live-selection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let started = Date().addingTimeInterval(-600)
        // Two speakers take turns, with pauses long enough that every line stays its own row.
        let lines = (0..<40).map { "Line \($0) from speaker \($0 % 2 + 1) with enough words to drag across." }
        for (number, line) in lines.enumerated() {
            try store.append(Transcript(sessionID: "live-selection", startedAt: started, startSeconds: Double(number) * 10,
                                        endSeconds: Double(number) * 10 + 4, text: line, speakerID: "speaker-\(number % 2 + 1)", mode: "ambient"))
        }
        service.library.store = store
        service.library.refreshSessions()

        let host = NSHostingView(rootView: LiveView(service: service, library: service.library, timeline: service.timeline).padding(20))
        // The feed must scroll, so the window keeps its size instead of growing to fit every row.
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Jot live selection checks"
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil) }

        func rows() -> [LiveRowTextView] {
            ServiceGuidanceChecks.descendants(host).compactMap { $0 as? LiveRowTextView }
                .filter { $0.window != nil && !$0.string.isEmpty }
                .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        }
        /// Rows wholly inside the feed's viewport, top first.
        func visible() -> [LiveRowTextView] {
            rows().filter { row in
                guard let clip = row.enclosingScrollView?.contentView else { return false }
                return clip.convert(clip.bounds, to: nil).contains(row.convert(row.bounds, to: nil))
            }
        }
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                guard ContinuousClock.now < deadline else { throw Failure.failed("Timed out waiting for \(what)") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await wait("the feed's rows") { visible().count >= 4 }
        await ServiceGuidanceChecks.settle(window)
        guard let selection = rows().first?.selection else { throw Failure.failed("A row has no selection") }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        selection.pasteboard = clipboard

        /// The window point of a character's leading edge in a row.
        func point(_ row: LiveRowTextView, _ offset: Int) -> NSPoint {
            let glyph = row.layoutManager!.glyphIndexForCharacter(at: offset)
            var rect = row.layoutManager!.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: row.textContainer!)
            rect.origin.x += row.textContainerOrigin.x; rect.origin.y += row.textContainerOrigin.y
            return row.convert(NSPoint(x: rect.minX + 0.5, y: rect.midY), to: nil)
        }
        func event(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1)!
        }
        /// One press: the mouse goes down on the view under `from`, moves through `through`, and comes up, after `hold` when given.
        /// The down event goes straight to the view AppKit's hit test finds, because a window that is not key, as when someone
        /// is using this Mac during the run, spends a click on coming forward. The drags and the up wait in the window's queue,
        /// where the selection's own loop takes them.
        /// The view gets the event from the run loop, as it does from a real click. Called from this task it would run inside a
        /// main-queue job, and the main queue would then stand still for the whole drag.
        func press(_ from: NSPoint, through: [NSPoint] = [], clicks: Int = 1, flags: NSEvent.ModifierFlags = [], hold: TimeInterval = 0) async throws {
            guard let hit = window.contentView?.hitTest(from) else { throw Failure.failed("No view under \(from)") }
            for stop in through { window.postEvent(event(.leftMouseDragged, stop), atStart: false) }
            let target = hit
            nonisolated(unsafe) let down = event(.leftMouseDown, from, clicks: clicks, flags: flags)
            let ended = Flag()
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { target.mouseDown(with: down); ended.set = true }
            }
            if hold > 0 { try await Task.sleep(for: .seconds(hold)) }
            window.postEvent(event(.leftMouseUp, through.last ?? from, clicks: clicks, flags: flags), atStart: false)
            try await wait("the press to end") { ended.set }
        }

        // 1. Down in one speaker's row, up two rows later in the other speaker's and back again: one selection across all three.
        var shown = visible()
        let (first, second, third) = (shown[0], shown[1], shown[2])
        try await press(point(first, 5), through: [point(second, 3), point(third, 6)])
        let expected = [String(first.string.dropFirst(5)), second.string, String(third.string.prefix(6))].joined(separator: "\n")
        try require(selection.text == expected, "Dragging down across rows selected \(String(describing: selection.text)), not \(expected)")
        try require(selection.holdsFeed, "A selection did not hold the feed still")
        try require(first.painted == NSRange(location: 5, length: first.length - 5), "The first row painted \(String(describing: first.painted))")
        try require(second.painted == NSRange(location: 0, length: second.length), "The middle row painted \(String(describing: second.painted))")
        try require(third.painted == NSRange(location: 0, length: 6), "The last row painted \(String(describing: third.painted))")
        try require(shown[3].painted == nil, "A row outside the drag is painted")
        try require(first.selectedRange().length == 0, "AppKit's own selection is in use")
        try ServiceGuidanceChecks.snapshot(host, name: "live-selection-across-rows")

        // 2. ⌘C, the way the Edit menu sends it, copies exactly those words to the selection's clipboard.
        try require(window.firstResponder === first, "The pressed row is not the first responder")
        try require(NSApp.sendAction(#selector(NSText.copy(_:)), to: window.firstResponder, from: nil), "Nothing took Copy")
        try require(clipboard.string(forType: .string) == expected, "Copy put \(String(describing: clipboard.string(forType: .string))) on the clipboard")

        // 3. Dragging upward gives the same words.
        try await press(point(third, 6), through: [point(first, 5)])
        try require(selection.text == expected, "Dragging up across rows selected \(String(describing: selection.text))")

        // 4. Shift-click moves the end of the selection and keeps where it began: the drag above began in the third row.
        try await press(point(second, 4), flags: .shift)
        try require(selection.text == String(second.string.dropFirst(4)) + "\n" + String(third.string.prefix(6)),
                    "Shift-click selected \(String(describing: selection.text))")

        // 5. A double-click selects the word under the pointer.
        try await press(point(second, 1), clicks: 2)
        try require(selection.text == "Line", "A double-click selected \(String(describing: selection.text))")

        // 6. A plain click lets go of the selection and of the feed.
        try await press(point(first, 2))
        try require(selection.text == nil && !selection.holdsFeed, "A click did not release the selection")

        // 6b. A drag from the end of one row into the gap under it covers no words, so it holds nothing either.
        let gap = NSPoint(x: point(first, first.length - 1).x + 40, y: (first.convert(first.bounds, to: nil).minY + second.convert(second.bounds, to: nil).maxY) / 2)
        try await press(NSPoint(x: gap.x, y: point(first, 0).y), through: [gap])
        try require(selection.text == nil && !selection.holdsFeed, "A drag over no words held the feed: \(String(describing: selection.text))")
        try require(rows().allSatisfy { $0.painted == nil }, "A released selection is still painted")

        // 7. Holding the drag below the feed scrolls it; the selection ends up reaching rows that were out of view.
        guard let scroll = first.enclosingScrollView else { throw Failure.failed("The feed has no scroll view") }
        scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
        await ServiceGuidanceChecks.settle(window)
        shown = visible()
        try require(shown.count >= 2, "No rows at the top of the feed")
        let top = shown[0], topText = top.string
        let below = { () -> Set<String> in Set(rows().map(\.string)) }()
        let clip = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        let start = scroll.contentView.bounds.origin
        try await press(point(top, 5), through: [NSPoint(x: clip.midX, y: clip.minY - 60)], hold: 1.5)
        try require(scroll.contentView.bounds.origin != start, "The held drag did not scroll the feed")
        await ServiceGuidanceChecks.settle(window)
        let scrolled = (selection.text ?? "").components(separatedBy: "\n")
        try require(scrolled.first == String(topText.dropFirst(5)), "The scrolled selection starts with \(scrolled.first ?? "nothing")")
        try require(scrolled.count > shown.count, "Scrolling during the drag did not extend the selection: \(scrolled.count) rows")
        try require(scrolled.contains { !below.contains($0) } || scrolled.count > below.count, "The selection reached no row beyond those first laid out")
        let order = lines.filter { scrolled.dropFirst().contains($0) }
        try require(Array(scrolled.dropFirst().dropLast()) == Array(order.prefix(scrolled.count - 2)), "The scrolled selection skipped or reordered rows")
        try ServiceGuidanceChecks.snapshot(host, name: "live-selection-after-scroll")

        // 8. With the focused row scrolled out of the feed, ⌘C still copies.
        clipboard.clearContents()
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
        window.postEvent(key, atStart: false)
        try await Task.sleep(for: .milliseconds(300))
        try require(selection.text != nil && clipboard.string(forType: .string) == selection.text, "⌘C after scrolling copied \((clipboard.string(forType: .string) ?? "nothing").prefix(60))")

        // 8b. In the same state Escape lets the selection go. Both keys went through the selection's key monitor only if the
        // lazy feed dropped the pressed row; say which way this run went.
        print(window.firstResponder === window ? "NOTE: the pressed row left the feed; ⌘C and Escape used the key monitor."
              : "NOTE: the pressed row stayed in the feed; the key monitor was not exercised.")
        if window.firstResponder === window {
            window.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)!, atStart: false)
            try await wait("Escape to release the selection") { selection.text == nil && !selection.holdsFeed }
        }

        // 9. Select All takes every row, and Escape lets go.
        try require(NSApp.sendAction(#selector(NSText.selectAll(_:)), to: rows().first, from: nil), "Nothing took Select All")
        try require(selection.text == lines.joined(separator: "\n"), "Select All did not take every row")
        rows().first?.cancelOperation(nil)
        try require(selection.text == nil && !selection.holdsFeed, "Escape did not release the selection")
        try require(NSPasteboard.general !== clipboard, "The check used the shared clipboard")
        print("PASS: live selection across rows, copy, shift-click, word select, scroll while dragging.")
    }
}
