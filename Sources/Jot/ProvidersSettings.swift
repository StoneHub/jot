import SwiftUI
import JotCore
import JotService

/// Settings → Providers: multi-provider configuration (Apple Intelligence, Direct API / Local HTTP, and opt-in CLI harnesses)
/// plus independent per-feature routing pickers. Audio and speech-to-text always stay on-device.
struct ProvidersSettings: View {
    @ObservedObject var service: SpeechService
    @State private var expandedIDs: Set<String> = []
    @State private var detectedBinaries: [ProviderKind: String] = [:]
    @State private var routeResetMessage: String?

    private var catalog: ProviderCatalog { service.providerCatalog }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                featureRoutingGroup
                providersGroup
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
        }
        .onAppear {
            refreshCLIDetection()
            expandInitialProviderIfNeeded()
        }
    }

    // MARK: - Feature Routing

    private var featureRoutingGroup: some View {
        SettingsGroup(title: "Feature routing", symbol: "arrow.triangle.branch") {
            if let routeResetMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(routeResetMessage).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Dismiss") { self.routeResetMessage = nil }
                        .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.tint)
                }
                .padding(.horizontal, JotTheme.Padding.row)
                .padding(.vertical, 8)
                RowDivider()
            }
            let features = ChosenModel.Feature.allCases
            ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                if index > 0 { RowDivider() }
                featureRouteRow(feature)
            }
        }
    }

    private func featureRouteRow(_ feature: ChosenModel.Feature) -> some View {
        let selected = service.routedProvider(for: feature)
        let enabledHTTP = catalog.entries(in: .directHTTP).filter(\.enabled)
        let enabledCLI = catalog.entries(in: .cliHarness).filter { $0.enabled && detectedBinaries[$0.kind] != nil }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(feature.title).fixedSize()
                Spacer(minLength: 12)
                routeControl(feature: feature, selected: selected, enabledHTTP: enabledHTTP, enabledCLI: enabledCLI)
                    .layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(feature.title)
                routeControl(feature: feature, selected: selected, enabledHTTP: enabledHTTP, enabledCLI: enabledCLI)
            }
        }
        .padding(.horizontal, JotTheme.Padding.row)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
    }

    private func routeControl(feature: ChosenModel.Feature,
                              selected: ProviderEntry,
                              enabledHTTP: [ProviderEntry],
                              enabledCLI: [ProviderEntry]) -> some View {
        HStack(spacing: 8) {
            if selected.kind.isCLIHarness {
                Text("~2s")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: JotTheme.Radius.badge))
            }
            Menu {
                Section("On-device") {
                    if let apple = catalog.entry(id: ProviderEntry.appleID) {
                        routeMenuItem(apple, selectedID: selected.id, disabledReason: nil) {
                            routeResetMessage = nil
                            service.setRoute(apple.id, for: feature)
                        }
                    }
                }
                if !enabledHTTP.isEmpty {
                    Section("Direct API & Local HTTP") {
                        ForEach(enabledHTTP) { entry in
                            routeMenuItem(entry, selectedID: selected.id, disabledReason: nil) {
                                routeResetMessage = nil
                                service.setRoute(entry.id, for: feature)
                            }
                        }
                    }
                }
                if !enabledCLI.isEmpty {
                    Section("CLI Harnesses (slower · ~1.5–4s)") {
                        ForEach(enabledCLI) { entry in
                            routeMenuItem(entry, selectedID: selected.id,
                                          disabledReason: feature.allowsCLIHarness ? nil : "Slow for live cleanup") {
                                routeResetMessage = nil
                                service.setRoute(entry.id, for: feature)
                            }
                        }
                    }
                }
            } label: {
                Text(selected.routingLabel)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: JotTheme.Radius.control))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("route-\(feature.rawValue)")
        }
    }

    @ViewBuilder
    private func routeMenuItem(_ entry: ProviderEntry,
                               selectedID: String,
                               disabledReason: String?,
                               action: @escaping () -> Void) -> some View {
        let title = disabledReason.map { "\(entry.routingLabel) — \($0)" } ?? entry.routingLabel
        Button(action: action) {
            if entry.id == selectedID {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(disabledReason != nil)
    }

    // MARK: - Providers List

    private var providersGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "server.rack").foregroundStyle(.tint)
                Text("Providers").font(.headline)
                Spacer(minLength: 8)
                Button {
                    let added = service.addCustomProvider()
                    expandedIDs.insert(added.id)
                } label: {
                    Label("Add custom", systemImage: "plus")
                }
                .controlSize(.small)
                .modifier(GlassButton())
                .tint(nil)
                .accessibilityIdentifier("providers-add-custom")
            }
            .padding(.leading, 4)

            VStack(spacing: 0) {
                providerSection(.builtIn, entries: catalog.entries(in: .builtIn))
                RowDivider()
                providerSection(.directHTTP, entries: catalog.entries(in: .directHTTP))
                RowDivider()
                providerSection(.cliHarness, entries: catalog.entries(in: .cliHarness))
            }
            .modifier(GroupSurface())
        }
    }

    @ViewBuilder
    private func providerSection(_ group: ProviderKind.Group, entries: [ProviderEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(group.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, JotTheme.Padding.row)
                .padding(.top, 11)
                .padding(.bottom, 4)

            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if index > 0 { RowDivider() }
                ProviderRowView(
                    service: service,
                    entry: entry,
                    binaryPath: detectedBinaries[entry.kind],
                    isExpanded: expandedIDs.contains(entry.id),
                    toggleExpanded: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            if expandedIDs.contains(entry.id) { expandedIDs.remove(entry.id) }
                            else { expandedIDs.insert(entry.id) }
                        }
                    },
                    onEnableExpand: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            _ = expandedIDs.insert(entry.id)
                        }
                    },
                    onRoutesReset: { providerName, features in
                        let names = features.map(\.title).joined(separator: ", ")
                        routeResetMessage = "\(providerName) turned off — switched \(names) back to Apple Intelligence."
                    }
                )
            }
        }
    }

    private func refreshCLIDetection() {
        var found: [ProviderKind: String] = [:]
        for kind in [ProviderKind.claudeCLI, .codexCLI, .piCLI] {
            if let path = CLIHarnessLocator.locate(kind) {
                found[kind] = path
            }
        }
        detectedBinaries = found
    }

    private func expandInitialProviderIfNeeded() {
        guard expandedIDs.isEmpty else { return }
        if let firstEnabled = catalog.entries(in: .directHTTP).first(where: \.enabled) {
            expandedIDs.insert(firstEnabled.id)
        }
    }
}

/// Compact lock badge displayed in the Providers page title bar.
struct AudioOnDeviceBadge: View {
    var body: some View {
        Label("Audio & STT: On-device", systemImage: "lock.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: JotTheme.Radius.control))
    }
}

// MARK: - Provider Row

private struct ProviderRowView: View {
    @ObservedObject var service: SpeechService
    let entry: ProviderEntry
    let binaryPath: String?
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let onEnableExpand: () -> Void
    let onRoutesReset: (String, [ChosenModel.Feature]) -> Void

    @State private var name = ""
    @State private var endpoint = ""
    @State private var model = ""
    @State private var apiKey = ""
    @State private var hasKey = false
    @State private var testing = false
    @State private var testResult: TestOutcome?

    private struct TestOutcome {
        let ok: Bool
        let label: String
    }

    private var isExpandable: Bool { entry.kind != .appleIntelligence }

    private var toggleDisabled: Bool {
        if entry.kind == .appleIntelligence { return true }
        if entry.kind.isCLIHarness && binaryPath == nil { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            if isExpanded && isExpandable {
                expandedEditor
            }
        }
        .onAppear { syncFieldsFromEntry() }
        .onChange(of: entry) { _, _ in syncFieldsFromEntry() }
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(entry.trimmedName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(toggleDisabled && !entry.enabled ? .secondary : .primary)
                    .lineLimit(1)
                if let tag = entry.kind.cliCommandTag {
                    Text("(\(tag))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                statusBadge
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isExpandable { toggleExpanded() }
            }

            Spacer(minLength: 8)

            if !isExpanded && entry.enabled && !entry.trimmedModel.isEmpty && entry.kind != .appleIntelligence {
                Text(entry.trimmedModel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: JotTheme.Radius.badge))
                    .lineLimit(1)
            }

            Toggle(entry.trimmedName, isOn: Binding(
                get: { entry.enabled },
                set: { newValue in
                    var updated = entry
                    updated.enabled = newValue
                    let reset = service.updateProvider(updated)
                    if !reset.isEmpty { onRoutesReset(entry.trimmedName, reset) }
                    if newValue && isExpandable { onEnableExpand() }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(toggleDisabled)

            if isExpandable {
                Button(action: toggleExpanded) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse \(entry.trimmedName)" : "Expand \(entry.trimmedName)")
            } else {
                Color.clear.frame(width: 18, height: 18).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, JotTheme.Padding.row)
        .padding(.vertical, 9)
        .frame(minHeight: 42)
    }

    @ViewBuilder
    private var statusBadge: some View {
        let status = computedStatus
        HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 6, height: 6)
            Text(status.text)
                .font(.caption)
                .foregroundStyle(status.color == .green ? .green : .secondary)
                .lineLimit(1)
        }
    }

    private var computedStatus: (color: Color, text: String) {
        if let testResult {
            return testResult.ok ? (.green, "Connected") : (.orange, testResult.label)
        }
        switch entry.kind {
        case .appleIntelligence:
            let availability = AppleIntelligenceProvider().availability
            return availability == .available ? (.green, "On-device · Ready") : (.orange, "Unavailable")
        case .gemini, .anthropic, .openAI, .customOpenAI:
            guard entry.enabled else { return (.secondary.opacity(0.6), "Not configured") }
            guard let config = entry.remoteConfiguration else { return (.orange, "Check endpoint") }
            if config.isOnDevice {
                return (.green, entry.endpointHostSummary ?? "localhost")
            }
            if entry.kind.requiresAPIKey && !hasKey {
                return (.orange, "API key needed")
            }
            return (.green, hasKey ? "Configured" : "Ready")
        case .claudeCLI, .codexCLI, .piCLI:
            if binaryPath != nil { return (.green, "Detected") }
            return (.secondary.opacity(0.6), "Not found")
        }
    }

    // MARK: - Expanded Inline Editor

    private var expandedEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            if entry.kind.isHTTP {
                httpFields
            } else if entry.kind.isCLIHarness {
                cliFields
            }
            footerActions
        }
        .padding(.horizontal, JotTheme.Padding.row + 4)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .background(.quaternary.opacity(0.18))
    }

    @ViewBuilder
    private var httpFields: some View {
        if entry.isCustom {
            inlineFieldRow("Name") {
                TextField("oMLX Local", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { _, value in
                        commitChange { $0.name = value }
                    }
            }
        }
        inlineFieldRow("Endpoint") {
            TextField(entry.kind.defaultEndpoint, text: $endpoint)
                .textFieldStyle(.roundedBorder)
                .onChange(of: endpoint) { _, value in
                    testResult = nil
                    commitChange { $0.endpoint = value }
                }
        }
        inlineFieldRow("Model") {
            TextField(entry.kind.defaultModel, text: $model)
                .textFieldStyle(.roundedBorder)
                .onChange(of: model) { _, value in
                    testResult = nil
                    commitChange { $0.model = value }
                }
        }
        inlineFieldRow("API key") {
            HStack(spacing: 8) {
                SecureField(hasKey ? "Saved in Keychain" : (entry.kind.requiresAPIKey ? "Paste API key" : "Optional"),
                            text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                Button("Save") {
                    service.saveAPIKey(apiKey, forProviderID: entry.id)
                    apiKey = ""
                    clearLegacyKeyPointer()
                    refreshKey()
                    testResult = nil
                }
                .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasKey {
                    Button("Remove") {
                        service.removeAPIKey(forProviderID: entry.id)
                        if let legacy = entry.legacyKeyAccount {
                            service.removeAPIKey(forProviderID: legacy)
                        }
                        clearLegacyKeyPointer()
                        refreshKey()
                        testResult = nil
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var cliFields: some View {
        inlineFieldRow("Command") {
            let display: String = {
                guard let binaryPath else { return "Not installed (\(entry.kind.cliBinaryName ?? ""))" }
                let sub = entry.kind == .codexCLI ? "exec" : "-p"
                return "\(binaryPath) \(sub)"
            }()
            Text(display)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(binaryPath != nil ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: JotTheme.Radius.control))
        }
        inlineFieldRow("Model") {
            TextField("Default", text: $model)
                .textFieldStyle(.roundedBorder)
                .onChange(of: model) { _, value in
                    testResult = nil
                    commitChange { $0.model = value }
                }
        }
        inlineFieldRow("Auth") {
            Text("Uses local CLI sign-in")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            if entry.isCustom {
                Button("Remove endpoint", role: .destructive) {
                    service.removeCustomProvider(id: entry.id)
                }
                .controlSize(.small)
            }
            Spacer(minLength: 8)
            if let testResult {
                Text(testResult.label)
                    .font(.caption)
                    .foregroundStyle(testResult.ok ? .green : .orange)
            }
            Button(testing ? "Testing…" : "Test") { runTest() }
                .controlSize(.small)
                .modifier(GlassButton())
                .tint(nil)
                .disabled(testing || !canRunTest)
        }
        .padding(.top, 2)
    }

    private func inlineFieldRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            control()
        }
    }

    private var canRunTest: Bool {
        if entry.kind.isHTTP { return entry.remoteConfiguration != nil }
        if entry.kind.isCLIHarness { return binaryPath != nil }
        return false
    }

    private func syncFieldsFromEntry() {
        if name != entry.name { name = entry.name }
        if endpoint != entry.endpoint { endpoint = entry.endpoint }
        if model != entry.model { model = entry.model }
        refreshKey()
    }

    private func refreshKey() {
        guard entry.kind.usesAPIKey else { hasKey = false; return }
        hasKey = service.hasAPIKey(for: entry)
    }

    private func commitChange(_ mutate: (inout ProviderEntry) -> Void) {
        var updated = entry
        mutate(&updated)
        if updated != entry { service.updateProvider(updated) }
    }

    private func clearLegacyKeyPointer() {
        guard entry.legacyKeyAccount != nil else { return }
        commitChange { $0.legacyKeyAccount = nil }
    }

    private func runTest() {
        testing = true
        testResult = nil
        let targetEntry = entry
        let resolvedBinary = binaryPath
        let readKey = service.dependencies.readProviderKey
        let startedAt = ContinuousClock.now
        Task {
            let request = ModelRequest(instructions: "Reply with the single word OK.", prompt: "Connection test.", maximumResponseTokens: 16)
            let outcome: TestOutcome
            do {
                if targetEntry.kind.isHTTP {
                    guard let configuration = targetEntry.remoteConfiguration else {
                        testResult = TestOutcome(ok: false, label: "Check endpoint")
                        testing = false
                        return
                    }
                    let provider = RemoteModelProvider(configuration: configuration, key: { readKey(targetEntry) })
                    _ = try await provider.generate(request)
                } else if targetEntry.kind.isCLIHarness {
                    let provider = CLIHarnessProvider(kind: targetEntry.kind, model: targetEntry.model, binaryPath: resolvedBinary, timeout: 30)
                    _ = try await provider.generate(request)
                }
                let elapsed = startedAt.duration(to: .now)
                let ms = Int((Double(elapsed.components.seconds) * 1000) + (Double(elapsed.components.attoseconds) / 1e15))
                let formatted = ms >= 1000 ? String(format: "%.1f s", Double(ms) / 1000.0) : "\(max(1, ms)) ms"
                outcome = TestOutcome(ok: true, label: "Connected · \(formatted)")
            } catch let error as ModelUnavailable where error.reason == "unauthorized" {
                outcome = TestOutcome(ok: false, label: "Key refused")
            } catch RemoteModelProvider.Failure.status(let code) {
                outcome = TestOutcome(ok: false, label: "HTTP \(code)")
            } catch RemoteModelProvider.Failure.malformedResponse {
                outcome = TestOutcome(ok: false, label: "Unexpected reply")
            } catch CLIHarnessProvider.Failure.exitStatus(let code) {
                outcome = TestOutcome(ok: false, label: "Exit \(code)")
            } catch CLIHarnessProvider.Failure.timedOut {
                outcome = TestOutcome(ok: false, label: "Timed out")
            } catch CLIHarnessProvider.Failure.emptyOutput {
                outcome = TestOutcome(ok: false, label: "Empty reply")
            } catch {
                outcome = TestOutcome(ok: false, label: "No answer")
            }
            testResult = outcome
            testing = false
        }
    }
}
