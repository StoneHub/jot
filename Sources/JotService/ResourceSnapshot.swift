import Foundation
import Combine
import Darwin
import JotCore

public struct ResourceSnapshot: Codable, Sendable {
    public var valid = false
    public var processCPUPercent: Double = 0
    public var cpuValid = false
    public var residentMiB: Double = 0
    public var physicalFootprintMiB: Double = 0
    public var systemMemoryGiB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824
    public var thermalState: String = "unknown"
    public var uptimeSeconds: Double = 0
    public var processID: Int32 = getpid()
    public var sampleTimestamp: Date = Date()
    public var acceleratorPolicy = "Core ML: CPU + Neural Engine requested; actual placement not measured"

    public init(
        valid: Bool = false,
        processCPUPercent: Double = 0,
        cpuValid: Bool = false,
        residentMiB: Double = 0,
        physicalFootprintMiB: Double = 0,
        systemMemoryGiB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824,
        thermalState: String = "unknown",
        uptimeSeconds: Double = 0,
        processID: Int32 = getpid(),
        sampleTimestamp: Date = Date(),
        acceleratorPolicy: String = "Core ML: CPU + Neural Engine requested; actual placement not measured"
    ) {
        self.valid = valid
        self.processCPUPercent = processCPUPercent
        self.cpuValid = cpuValid
        self.residentMiB = residentMiB
        self.physicalFootprintMiB = physicalFootprintMiB
        self.systemMemoryGiB = systemMemoryGiB
        self.thermalState = thermalState
        self.uptimeSeconds = uptimeSeconds
        self.processID = processID
        self.sampleTimestamp = sampleTimestamp
        self.acceleratorPolicy = acceleratorPolicy
    }

    public var cpuText: String { valid && cpuValid ? String(format: "%.1f%%", processCPUPercent) : "—" }
    public var memoryText: String { valid ? String(format: "%.0f MB", residentMiB) : "—" }
}

/// Frequently changing meters have their own observation boundary. Sampling them
/// must not invalidate every view that observes the speech service.
@MainActor public final class ResourceReadout: ObservableObject {
    @Published public var snapshot = ResourceSnapshot()
    private let sampler = ResourceSampler()
    private var visibleReaders: Set<UUID> = []
    private var timer: Timer?
    private var timerGeneration: UInt64 = 0
    private var settling = false
    public var isRefreshingVisibleMeters: Bool { !visibleReaders.isEmpty }

    public init() {}

    /// The service's existing tick supplies background samples. Visible readers
    /// share a separate meter-only timer, leaving capture/housekeeping cadence alone.
    public func refresh() {
        guard timer == nil else { return }
        snapshot = sampler.sample()
    }

    /// Memory is current immediately; CPU needs an interval wholly after the change.
    public func stateChanged() {
        snapshot = sampler.sample(resetCPU: true)
        settling = true
        stopTimer()
        let generation = timerGeneration
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.finishInterval(generation: generation) }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func setVisible(_ visible: Bool, reader: UUID) {
        if visible {
            let first = visibleReaders.isEmpty
            guard visibleReaders.insert(reader).inserted else { return }
            if first { stateChanged() }
        } else {
            visibleReaders.remove(reader)
            if visibleReaders.isEmpty && !settling { stopTimer() }
        }
    }

    private func finishInterval(generation: UInt64) {
        guard timer != nil, generation == timerGeneration else { return }
        snapshot = sampler.sample()
        settling = false
        if visibleReaders.isEmpty { stopTimer() }
    }

    private func stopTimer() {
        timerGeneration &+= 1
        timer?.invalidate()
        timer = nil
    }

    func shutdown() {
        stopTimer()
        visibleReaders.removeAll()
        settling = false
    }
}
