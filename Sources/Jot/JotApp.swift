import SwiftUI
import AppKit
import JotCore
import JotService

#if !JOT_WINDOW_CHECKS
@main
struct JotApp: App {
    @NSApplicationDelegateAdaptor(JotDelegate.self) var delegate
    @AppStorage(JotDefaultsKey.accentColor) private var accent = JotAccent.system.rawValue
    var body: some Scene {
        Window("Jot", id: "main") {
            // Every page must fit this size: below it nothing lays out, above it nothing may overflow the window.
            TranscriptView(service: delegate.service, library: delegate.service.library, setup: delegate.setup, delegate: delegate)
                .frame(minWidth: 520, minHeight: 420)
                .environment(\.jotAccent, JotAccent(saved: accent).color)
        }
        .defaultSize(width: 920, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Set Up Jot…") { delegate.openSetup() }
            }
        }
        MenuBarExtra {
            MenuControls(service: delegate.service, delegate: delegate)
                .environment(\.jotAccent, JotAccent(saved: accent).color)
        } label: {
            JotMenuIconLabel(service: delegate.service)
        }.menuBarExtraStyle(.window)
    }
}
#endif

private struct JotMenuIconLabel: View {
    @ObservedObject var service: SpeechService

    var body: some View {
        let failed = service.startupFailure != nil
        Image(nsImage: (failed || service.isPaused) ? JotMenuIcon.paused : JotMenuIcon.ready)
            .accessibilityLabel(failed ? "Jot startup failed" : (service.isPaused ? "Jot paused" : "Jot controls"))
            .help(failed ? "Jot startup failed — open Jot to recover" : (service.isPaused ? "Jot is paused — open controls to resume" : "Jot — open speech controls"))
    }
}

/// Native template icons let macOS supply contrast against light and dark menu bars.
private enum JotMenuIcon {
    static let ready: NSImage = templateImage(description: "Jot") {
        drawWaveform()
    }

    static let paused: NSImage = templateImage(description: "Jot paused") {
        drawWaveform()

        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setLineCap(.round)
        context.move(to: CGPoint(x: 2.5, y: 2.5))
        context.addLine(to: CGPoint(x: 15.5, y: 15.5))
        context.setBlendMode(.clear)
        context.setLineWidth(5)
        context.strokePath()
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineCap(.round)
        context.setLineWidth(2.25)
        context.move(to: CGPoint(x: 2.5, y: 2.5))
        context.addLine(to: CGPoint(x: 15.5, y: 15.5))
        context.strokePath()
        context.restoreGState()
    }

    private static func drawWaveform() {
        for (index, height) in [5.0, 10, 16, 10, 5].enumerated() {
            NSBezierPath(roundedRect: NSRect(x: 1 + Double(index) * 3.4,
                y: (18 - height) / 2, width: 2.5, height: height),
                xRadius: 1.25, yRadius: 1.25).fill()
        }
    }

    private static func templateImage(description: String, draw: @escaping () -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}

struct JotBrand: View {
    @Environment(\.jotAccent) private var accent
    var compact = false
    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: JotMenuIcon.ready)
                .renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(.white).padding(10)
                .frame(width: compact ? 40 : 48, height: compact ? 40 : 48)
                .background(accent.gradient, in: RoundedRectangle(cornerRadius: JotTheme.Radius.panel))
                .overlay(RoundedRectangle(cornerRadius: JotTheme.Radius.panel).strokeBorder(.white.opacity(JotTheme.Tint.stroke)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Jot").font(compact ? .title2.weight(.bold) : .largeTitle.weight(.bold))
                Text("Local dictation").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
final class JotDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    let service = SpeechService(dependencies: DemoMode.dependencies ?? .live)
    #else
    let service = SpeechService()
    #endif
    let updater = AppUpdater()
    let setup = SetupFlow()
    private let appearance = JotAppearanceFollower()
    weak var mainWindow: NSWindow?
    var openAction: (() -> Void)?
    private var closeObserver: NSObjectProtocol?
    private var terminationTask: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        appearance.start()
        // A Release build outside /Applications installs itself there, or hands off to an installed copy that is not older.
        #if !DEBUG
        InstallLocation.settle()
        #endif
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Use the bundled artwork directly while Launch Services refreshes its icon cache.
        if let url = Bundle.main.url(forResource: "Jot", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            icon.isTemplate = false
            NSApp.applicationIconImage = icon
        }
        // Setup decides before the service opens the store, whose file marks an existing install. While setup is open, it asks for each permission itself.
        setup.launch(readiness: service.setupReadiness)
        Task {
            await service.launch(askPermissions: !setup.progress.offeredAtLaunch)
            if service.startupFailure != nil { showWindow() }
        }
        updater.startDailyChecks()
    }
    /// The Set Up Jot command: setup where it left off, in the main window.
    func openSetup() {
        setup.open(readiness: service.setupReadiness)
        showWindow()
    }
    func attach(_ window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        window.tabbingMode = .disallowed
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { _ = NSApp.setActivationPolicy(.accessory) }
        }
        NSApp.setActivationPolicy(.regular)
    }
    /// The menu bar's update line: the main window, on Models & updates.
    func showUpdates() {
        updater.revealRequested = true
        showWindow()
    }
    /// The menu bar's live strip: the main window, on Live.
    func showLive() {
        service.showLive()
        showWindow()
    }
    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        openAction?()
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(); return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        updater.stopDailyChecks()
        if service.recording.isTerminated { return .terminateNow }
        if terminationTask != nil { return .terminateLater }
        guard service.needsTerminationDrain else {
            service.shutdown()
            return .terminateNow
        }
        terminationTask = Task { @MainActor [weak self] in
            if let self {
                await self.service.drainForQuit()
                self.terminationTask = nil
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        updater.stopDailyChecks()
        terminationTask?.cancel()
        terminationTask = nil
        service.shutdown()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct WindowAttachment: NSViewRepresentable {
    let attach: (NSWindow) -> Void
    func makeNSView(context: Context) -> AttachmentView { AttachmentView(attach: attach) }
    func updateNSView(_ view: AttachmentView, context: Context) {}
    final class AttachmentView: NSView {
        let attach: (NSWindow) -> Void
        init(attach: @escaping (NSWindow) -> Void) { self.attach = attach; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { DispatchQueue.main.async { self.attach(window) } }
        }
    }
}
