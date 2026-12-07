import Combine
import Foundation
import JotCore
import JotEngine
@testable import JotService

extension RecoveryFlowChecks {
    @MainActor static func checkResourceReadoutTransitions(directory: URL) async throws {
        let service = SpeechService(dependencies: .init(
            infer: { _, _, _ in SpeechOutput(transcripts: [], text: "", processingSeconds: 0) },
            deliver: { _, _ in fatalError("Resource checks must not deliver text") },
            now: Date.init,
            unloadModels: { _ in }))
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        defer { service.shutdown() }
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else { throw NSError(domain: "ResourceReadoutChecks", code: 1,
                                                 userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        let store = try TranscriptStore(directory: directory.appendingPathComponent("resource-transitions"), key: .scratch)
        service.beginRecoveryVerification(store: store, startedAt: Date())
        func seedOldReading() {
            service.resourceReadout.snapshot = ResourceSnapshot(valid: true, processCPUPercent: 13.8,
                cpuValid: true, residentMiB: 626, sampleTimestamp: .distantPast)
        }
        seedOldReading()
        service.pause()
        while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
        try check(service.resources.valid && !service.resources.cpuValid && service.resources.cpuText == "—",
                     "Pause retained the previous CPU reading or invented a measured zero")
        try check(service.resources.sampleTimestamp > Date().addingTimeInterval(-2), "Pause retained old memory")
        try await Task.sleep(for: .milliseconds(1200))
        try check(service.resources.cpuValid, "Pause did not finish a fresh CPU interval promptly")
        seedOldReading()
        service.unloadModels()
        let unloadDeadline = ContinuousClock.now + .seconds(3)
        while (service.modelsLoaded || service.isTransitioning) && ContinuousClock.now < unloadDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(!service.modelsLoaded && !service.resources.cpuValid && service.resources.cpuText == "—",
                     "Unload retained the previous CPU reading")
        try check(service.resources.sampleTimestamp > Date().addingTimeInterval(-2), "Unload retained old memory")
        try await Task.sleep(for: .milliseconds(1200))
        try check(service.resources.cpuValid && !service.capture.running && service.transcriber.isIdle,
                     "Fresh paused readings were missing or started capture/inference")
        let idleTimestamp = service.resources.sampleTimestamp
        try await Task.sleep(for: .milliseconds(1200))
        try check(service.resources.sampleTimestamp == idleTimestamp, "Hidden paused meters kept a fast timer")
        print("PASS: pause and unload replace stale memory immediately, measure a fresh CPU interval, and stop their settling timer without capture.")

        let first = UUID(), second = UUID()
        var publications = 0, wholeServiceChanges = 0
        let meter = service.resourceReadout.$snapshot.dropFirst().sink { _ in publications += 1 }
        let wholeService = service.objectWillChange.sink { wholeServiceChanges += 1 }
        defer { meter.cancel(); wholeService.cancel() }
        service.resourceReadout.setVisible(true, reader: first)
        let initial = service.resources.sampleTimestamp
        service.resourceReadout.setVisible(true, reader: second)
        service.resourceReadout.setVisible(true, reader: first)
        try check(service.resources.sampleTimestamp == initial, "A second meter restarted shared measurement")
        try await Task.sleep(for: .milliseconds(1200))
        try check(service.resources.cpuValid && publications == 2, "Visible meters did not share one sampler/timer")
        service.resourceReadout.setVisible(false, reader: first)
        try check(service.resourceReadout.isRefreshingVisibleMeters, "Closing one meter stopped another")
        try await Task.sleep(for: .milliseconds(1100))
        try check(publications == 3 && wholeServiceChanges == 0, "Visible sampling duplicated timers or redrew the service")
        service.resourceReadout.setVisible(false, reader: second)
        let stopped = service.resources.sampleTimestamp
        try await Task.sleep(for: .milliseconds(1100))
        try check(service.resources.sampleTimestamp == stopped && !service.resourceReadout.isRefreshingVisibleMeters,
                     "Closing every meter left fast sampling running")
        print("PASS: two visible readers share one timer; removing the last reader stops it; meter updates never publish whole-service changes.")
    }

    /// The process's CPU time from getrusage, which ps agrees with.
    static func kernelCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    /// Keeps one core busy for half a second and compares the CPU readout with the kernel's count.
    static func checkCPUReadout() {
        let sampler = ResourceSampler()
        _ = sampler.sample()
        let began = ProcessInfo.processInfo.systemUptime
        let kernelBegan = kernelCPUSeconds()
        while ProcessInfo.processInfo.systemUptime - began < 0.5 {}
        let readout = sampler.sample().processCPUPercent
        let expected = (kernelCPUSeconds() - kernelBegan) / (ProcessInfo.processInfo.systemUptime - began) * 100
        precondition(abs(readout - expected) < expected / 10, "CPU readout \(readout)% disagrees with the kernel's \(expected)%")
        print("PASS: the CPU readout matches the kernel's count while the process keeps a core busy.")
    }

    /// A finished recognition samples CPU for `jot diagnostics`, and the readout must still count that recognition's CPU. Each readout covers the time since the one before it, so weighting each by its interval adds up the CPU they report together.
    @MainActor static func checkCPUReadoutWhileListening(directory: URL) async throws {
        let probe = Probe()
        let store = try TranscriptStore(directory: directory.appendingPathComponent("cpu"), key: .scratch)
        let service = SpeechService(dependencies: .init(infer: { _, _, _ in
            let began = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - began < 0.2 {}
            return SpeechOutput(transcripts: [], text: "", processingSeconds: 0.2)
        }, deliver: { _, text in try probe.deliver(text) }, now: { probe.now }))
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        // Digital silence waits for the hard limit, so the shortest one keeps recognition coming.
        service.settings.set(JotSettings.chunkMaximumSeconds, 1.0)
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        defer { service.shutdown(); try? service.settings.reset(JotSettings.chunkMaximumSeconds) }
        var readouts: [(snapshot: ResourceSnapshot, kernelSeconds: Double)] = []
        let watcher = service.resourceReadout.$snapshot.dropFirst().sink { readouts.append(($0, kernelCPUSeconds())) }
        defer { watcher.cancel() }
        // Digital silence in real time: every second the limit closes a chunk, and its recognition keeps a core busy for 0.2 seconds. The tick publishes the readout once a second.
        for _ in 1...16 {
            probe.now += 0.2
            service.ingestRecoveryVerification(samples: Array(repeating: 0, count: 3_200), rms: 0, at: probe.now)
            service.tickRecoveryVerification()
            await service.waitForRecoveryVerification()
            try await Task.sleep(for: .milliseconds(200))
        }
        precondition(readouts.count == 4, "The tick published the CPU readout \(readouts.count) times in 16 ticks, not 4")
        let span = readouts[3].snapshot.uptimeSeconds - readouts[0].snapshot.uptimeSeconds
        let reportedSeconds = zip(readouts, readouts.dropFirst()).reduce(0.0) { total, pair in
            total + pair.1.snapshot.processCPUPercent / 100 * (pair.1.snapshot.uptimeSeconds - pair.0.snapshot.uptimeSeconds)
        }
        let readout = reportedSeconds / span * 100
        let expected = (readouts[3].kernelSeconds - readouts[0].kernelSeconds) / span * 100
        precondition(abs(readout - expected) < expected / 10, "Over three readouts of listening the CPU readout said \(readout)%, the kernel \(expected)%")
        print(String(format: "PASS: while each recognition keeps a core busy for 0.2 seconds, three CPU readouts in a row match the kernel's count (%.1f%% against %.1f%%).", readout, expected))
    }
}
