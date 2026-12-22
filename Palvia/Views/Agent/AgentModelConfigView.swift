import SwiftUI
import SwiftData

/// Represents a provider + specific model combination for selection.
struct ProviderModel: Identifiable, Hashable {
    let provider: LLMProvider
    let modelName: String

    var id: String { "\(provider.id.uuidString):\(modelName)" }
    var displayName: String { "\(provider.name) — \(modelName)" }
    var isDefault: Bool { modelName == provider.modelName }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: ProviderModel, rhs: ProviderModel) -> Bool {
        lhs.id == rhs.id
    }
}

/// Edit the effective rows in place. A value is pinned only after the user
/// picks one, so a provider change still flows through untouched fields.
struct AgentRequestEditor: View {
    let agent: Agent
    let provider: LLMProvider
    let settings: ModelRequestSettings
    @Environment(\.modelContext) private var modelContext
    @State private var editingTemperature = false

    var body: some View {
        let baseline = ModelRequestSettings(provider: provider, model: settings.model,
                                            overrides: .init(thinking: agent.thinkingLevelOverride))
        TokenCountRow(kind: .input, value: agent.inputBudgetOverride, defaultValue: baseline.inputBudget,
                      followLabel: L10n.Request.followModel, note: settings.inputSource.label) { count in
            agent.inputBudgetOverride = count
            save()
        }
        .accessibilityIdentifier(AccessibilityID.AgentList.inputBudget)

        TokenCountRow(kind: .output, value: agent.outputLimitOverride, defaultValue: baseline.configuredOutput,
                      followLabel: L10n.Request.followModel, effectiveValue: settings.outputLimit,
                      note: settings.outputDetail) { count in
            agent.outputLimitOverride = count
            save()
        }
        .accessibilityIdentifier(AccessibilityID.AgentList.outputLimit)

        Button {
            editingTemperature = true
        } label: {
            ModelParameterLabel(title: L10n.Request.temperature, value: settings.temperatureText,
                                detail: settings.temperatureDetail, inherited: agent.temperatureOverride == .inherit)
                .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityID.AgentList.temperature)
        .sheet(isPresented: $editingTemperature) {
            AgentTemperatureEditor(provider: provider, baseline: baseline, overrides: agent.requestOverrides) { choice in
                agent.temperatureOverride = choice
                save()
                editingTemperature = false
            }
        }

        Menu {
            Picker(L10n.ModelConfig.thinkingLevel, selection: Binding(
                get: { agent.thinkingLevelOverride },
                set: {
                    agent.thinkingLevelOverride = $0
                    save()
                }
            )) {
                Text(L10n.Request.followModel).tag(nil as ThinkingLevel?)
                ForEach(ThinkingLevel.allCases, id: \.self) { level in
                    Text(level.displayName).tag(Optional(level))
                }
            }
        } label: {
            ModelParameterLabel(title: L10n.ModelConfig.thinkingLevel, value: settings.thinkingValue,
                                detail: settings.thinkingDetail, inherited: agent.thinkingLevelOverride == nil,
                                icon: "chevron.up.chevron.down")
                .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityID.AgentList.thinkingLevel)
    }

    private func save() {
        agent.updatedAt = Date()
        try? modelContext.save()
    }
}

private struct AgentTemperatureEditor: View {
    let provider: LLMProvider
    let baseline: ModelRequestSettings
    let overrides: AgentRequestOverrides
    let apply: (AgentRequestOverrides.Temperature) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: Double?

    private var value: Double {
        if let draft { return draft }
        if case let .value(value) = overrides.temperature { return value }
        return baseline.capabilities.temperature ?? provider.temperature
    }

    var body: some View {
        let preview = ModelRequestSettings(provider: provider, model: baseline.model,
                                           overrides: .init(temperature: .value(value), thinking: overrides.thinking))
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 4) {
                        Text(L10n.Request.custom).font(.footnote).foregroundStyle(.secondary)
                        Text(value, format: .number.precision(.fractionLength(2)))
                            .font(.largeTitle.monospacedDigit().weight(.medium))
                    }
                    Slider(value: Binding(get: { value }, set: { draft = $0 }), in: 0...2, step: 0.05) {
                        Text(L10n.Request.temperature)
                    } minimumValueLabel: { Text("0") } maximumValueLabel: { Text("2") }
                    .accessibilityIdentifier(AccessibilityID.AgentList.temperatureSlider)
                    if preview.temperatureSource != .agent {
                        LabeledContent(preview.temperatureSource.label, value: preview.temperatureText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    option(.inherit, title: L10n.Request.followModel)
                        .accessibilityIdentifier(AccessibilityID.AgentList.followTemperature)
                    option(.omit, title: L10n.Request.omit)
                        .accessibilityIdentifier(AccessibilityID.AgentList.omitTemperature)
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(L10n.Request.temperature)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Common.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Request.applyValue) { apply(.value(value)) }
                        .accessibilityIdentifier(AccessibilityID.AgentList.applyTemperature)
                }
            }
        }
        .presentationDetents(typeSize > .large ? [.large] : [.height(380)])
    }

    private func option(_ choice: AgentRequestOverrides.Temperature, title: String) -> some View {
        let selected = draft == nil && overrides.temperature == choice
        return Button { apply(choice) } label: {
            HStack {
                Text(title)
                if selected { Image(systemName: "checkmark").font(.subheadline.weight(.semibold)) }
                Spacer()
                if choice == .inherit {
                    Text(baseline.temperatureText).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct AgentModelConfigView: View {
    @Bindable var agent: Agent
    @Environment(\.modelContext) private var modelContext
    /// Providers are loaded into @State instead of @Query so that
    /// external saves (e.g. provider deletion on the Settings tab)
    /// don't auto-fire a complex multi-section List batch update
    /// while another List is mid-update → UICollectionView crash.
    @State private var allProviders: [LLMProvider] = []

    /// Only show models that are explicitly enabled by the user.
    private var allProviderModels: [ProviderModel] {
        allProviders.flatMap { provider in
            provider.enabledModels.map { model in
                ProviderModel(provider: provider, modelName: model)
            }
        }
    }

    /// Provider+model combos excluding media-only providers (for LLM pickers).
    private var llmProviderModels: [ProviderModel] {
        allProviderModels.filter { !$0.provider.isMediaOnly }
    }

    /// Group ProviderModels by provider for sectioned picker display.
    private func groupedByProvider(_ models: [ProviderModel]) -> [(provider: LLMProvider, models: [ProviderModel])] {
        var seen = Set<UUID>()
        var groups: [(provider: LLMProvider, models: [ProviderModel])] = []
        for pm in models {
            if !seen.contains(pm.provider.id) {
                seen.insert(pm.provider.id)
                let providerModels = models.filter { $0.provider.id == pm.provider.id }
                groups.append((provider: pm.provider, models: providerModels))
            }
        }
        return groups
    }

    /// Builds grouped picker options with provider sections.
    @ViewBuilder
    private func groupedPickerOptions(_ models: [ProviderModel]) -> some View {
        let groups = groupedByProvider(models)
        if groups.count <= 1 {
            // Single provider: no need for sections
            ForEach(models) { pm in
                Text(pm.modelName).tag(pm.id)
            }
        } else {
            ForEach(groups, id: \.provider.id) { group in
                Section(group.provider.name) {
                    ForEach(group.models) { pm in
                        Text(pm.modelName).tag(pm.id)
                    }
                }
            }
        }
    }

    private var hasWhitelist: Bool { !agent.allowedModelIds.isEmpty }
    private var whitelistSet: Set<String> { Set(agent.allowedModelIds) }

    private var isPrimaryBlockedByWhitelist: Bool {
        guard hasWhitelist, let pmId = resolvePrimaryModelId() else { return false }
        return !whitelistSet.contains(pmId)
    }

    private var isSubAgentBlockedByWhitelist: Bool {
        guard hasWhitelist, let smId = resolveSubAgentModelId() else { return false }
        return !whitelistSet.contains(smId)
    }

    var body: some View {
        List {
            primarySection
            AgentRequestSettingsSection(agent: agent, isAgentEditor: true)
            fallbackSection
            subAgentSection
            imageGenerationSection
            videoGenerationSection
            modelWhitelistSection
            compressionSection
        }
        .navigationTitle(L10n.ModelConfig.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshProviders() }
    }

    private func refreshProviders() {
        let descriptor = FetchDescriptor<LLMProvider>(sortBy: [SortDescriptor(\.name)])
        allProviders = (try? modelContext.fetch(descriptor)) ?? []
    }

    // MARK: - Primary model

    @ViewBuilder
    private var primarySection: some View {
        Section {
            Picker(L10n.ModelConfig.primaryModel, selection: primaryBinding) {
                Text(L10n.ModelConfig.globalDefault).tag("" as String)
                groupedPickerOptions(llmProviderModels)
            }
            .accessibilityHint(L10n.ModelConfig.primaryModelFooter)
            if isPrimaryBlockedByWhitelist {
                whitelistWarningRow(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    text: L10n.ModelConfig.whitelistMissingPrimary
                )
            }
        }
    }

    private var primaryBinding: Binding<String> {
        Binding(
            get: {
                guard let pid = agent.primaryProviderId else { return "" }
                let modelOverride = agent.primaryModelNameOverride
                if let modelOverride {
                    return "\(pid.uuidString):\(modelOverride)"
                }
                if let provider = allProviders.first(where: { $0.id == pid }) {
                    return "\(pid.uuidString):\(provider.modelName)"
                }
                return ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    agent.primaryProviderId = nil
                    agent.primaryModelNameOverride = nil
                } else {
                    let parts = newValue.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let uid = UUID(uuidString: String(parts[0])) {
                        let modelName = String(parts[1])
                        agent.primaryProviderId = uid
                        if let provider = allProviders.first(where: { $0.id == uid }),
                           modelName == provider.modelName {
                            agent.primaryModelNameOverride = nil
                        } else {
                            agent.primaryModelNameOverride = modelName
                        }
                    }
                }
                agent.updatedAt = Date()
                try? modelContext.save()
            }
        )
    }

    // MARK: - Fallback chain

    @ViewBuilder
    private var fallbackSection: some View {
        Section {
            let chain = buildFallbackChain()
            if chain.isEmpty {
                Text(L10n.ModelConfig.noFallback)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(chain.enumerated()), id: \.offset) { index, pm in
                    HStack {
                        Text("\(index + 1).")
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .leading)
                        VStack(alignment: .leading) {
                            Text(pm.provider.name).font(.body)
                            Text(pm.modelName).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            removeFallback(at: index)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .onMove { source, destination in
                    var ids = agent.fallbackProviderIds
                    var names = agent.fallbackModelNames
                    ids.move(fromOffsets: source, toOffset: destination)
                    while names.count < ids.count { names.append("") }
                    names.move(fromOffsets: source, toOffset: destination)
                    agent.fallbackProviderIds = ids
                    agent.fallbackModelNames = names
                    agent.updatedAt = Date()
                    try? modelContext.save()
                }
            }

            Menu {
                let groups = groupedByProvider(availableFallbackModels)
                if groups.count <= 1 {
                    ForEach(availableFallbackModels) { pm in
                        Button(pm.modelName) { addFallback(pm) }
                    }
                } else {
                    ForEach(groups, id: \.provider.id) { group in
                        Section(group.provider.name) {
                            ForEach(group.models) { pm in
                                Button(pm.modelName) { addFallback(pm) }
                            }
                        }
                    }
                }
            } label: {
                Label(L10n.ModelConfig.addFallback, systemImage: "plus.circle")
            }
            .disabled(availableFallbackModels.isEmpty)
        } header: {
            Text(L10n.ModelConfig.fallbackChain)
        } footer: {
            Text(L10n.ModelConfig.fallbackFooter)
        }
    }

    private func buildFallbackChain() -> [ProviderModel] {
        let ids = agent.fallbackProviderIds
        let names = agent.fallbackModelNames
        return ids.enumerated().compactMap { (i, uid) -> ProviderModel? in
            guard let p = allProviders.first(where: { $0.id == uid }) else { return nil }
            let modelName = i < names.count && !names[i].isEmpty ? names[i] : p.modelName
            return ProviderModel(provider: p, modelName: modelName)
        }
    }

    private var availableFallbackModels: [ProviderModel] {
        let existingIds = Set(buildFallbackChain().map(\.id))
        let primaryId = primaryBinding.wrappedValue
        return llmProviderModels.filter { pm in
            pm.id != primaryId && !existingIds.contains(pm.id)
        }
    }

    private func addFallback(_ pm: ProviderModel) {
        var ids = agent.fallbackProviderIds
        var names = agent.fallbackModelNames
        ids.append(pm.provider.id)
        while names.count < ids.count - 1 { names.append("") }
        names.append(pm.modelName == pm.provider.modelName ? "" : pm.modelName)
        agent.fallbackProviderIds = ids
        agent.fallbackModelNames = names
        agent.updatedAt = Date()
        try? modelContext.save()
    }

    private func removeFallback(at index: Int) {
        var ids = agent.fallbackProviderIds
        var names = agent.fallbackModelNames
        ids.remove(at: index)
        if index < names.count { names.remove(at: index) }
        agent.fallbackProviderIds = ids
        agent.fallbackModelNames = names
        agent.updatedAt = Date()
        try? modelContext.save()
    }

    // MARK: - Sub-agent model

    @ViewBuilder
    private var subAgentSection: some View {
        Section {
            Picker(L10n.ModelConfig.subAgentModel, selection: subAgentBinding) {
                Text(L10n.ModelConfig.inheritFromPrimary).tag("" as String)
                groupedPickerOptions(llmProviderModels)
            }
            if isSubAgentBlockedByWhitelist {
                whitelistWarningRow(
                    icon: "exclamationmark.triangle.fill",
                    color: .orange,
                    text: L10n.ModelConfig.whitelistMissingSubAgent
                )
            }
        } header: {
            Text(L10n.ModelConfig.subAgentDefault)
        } footer: {
            Text(L10n.ModelConfig.subAgentFooter)
        }
    }

    private var subAgentBinding: Binding<String> {
        Binding(
            get: {
                guard let sid = agent.subAgentProviderId else { return "" }
                let override = agent.subAgentModelNameOverride
                if let override {
                    return "\(sid.uuidString):\(override)"
                }
                if let provider = allProviders.first(where: { $0.id == sid }) {
                    return "\(sid.uuidString):\(provider.modelName)"
                }
                return ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    agent.subAgentProviderId = nil
                    agent.subAgentModelNameOverride = nil
                } else {
                    let parts = newValue.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let uid = UUID(uuidString: String(parts[0])) {
                        let modelName = String(parts[1])
                        agent.subAgentProviderId = uid
                        if let provider = allProviders.first(where: { $0.id == uid }),
                           modelName == provider.modelName {
                            agent.subAgentModelNameOverride = nil
                        } else {
                            agent.subAgentModelNameOverride = modelName
                        }
                    }
                }
                agent.updatedAt = Date()
                try? modelContext.save()
            }
        )
    }

    // MARK: - Image Generation

    @ViewBuilder
    private var imageGenerationSection: some View {
        Section {
            Picker(L10n.ModelConfig.imageProvider, selection: imageProviderBinding) {
                Text(L10n.ModelConfig.imageProviderNone).tag("" as String)
                groupedPickerOptions(imageCapableProviderModels)
            }
        } header: {
            Text(L10n.ModelConfig.imageGenerationHeader)
        } footer: {
            Text(L10n.ModelConfig.imageProviderFooter)
        }
    }

    /// Provider+model combos that have image generation capabilities.
    private var imageCapableProviderModels: [ProviderModel] {
        allProviderModels.filter { pm in
            let caps = pm.provider.capabilities(for: pm.modelName)
            return caps.imageGenerationMode != .none
        }
    }

    private var imageProviderBinding: Binding<String> {
        Binding(
            get: {
                guard let pid = agent.imageProviderId else { return "" }
                let override = agent.imageModelNameOverride
                if let override {
                    return "\(pid.uuidString):\(override)"
                }
                if let provider = allProviders.first(where: { $0.id == pid }) {
                    return "\(pid.uuidString):\(provider.modelName)"
                }
                return ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    agent.imageProviderId = nil
                    agent.imageModelNameOverride = nil
                } else {
                    let parts = newValue.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let uid = UUID(uuidString: String(parts[0])) {
                        let modelName = String(parts[1])
                        agent.imageProviderId = uid
                        if let provider = allProviders.first(where: { $0.id == uid }),
                           modelName == provider.modelName {
                            agent.imageModelNameOverride = nil
                        } else {
                            agent.imageModelNameOverride = modelName
                        }
                    }
                }
                agent.updatedAt = Date()
                try? modelContext.save()
            }
        )
    }

    // MARK: - Video Generation

    @ViewBuilder
    private var videoGenerationSection: some View {
        Section {
            Picker(L10n.ModelConfig.videoProvider, selection: videoProviderBinding) {
                Text(L10n.ModelConfig.videoProviderNone).tag("" as String)
                groupedPickerOptions(videoCapableProviderModels)
            }
            if agent.videoProviderId != nil {
                Picker(L10n.ModelConfig.i2vProvider, selection: i2vProviderBinding) {
                    Text(L10n.ModelConfig.i2vSameAsT2V).tag("" as String)
                    groupedPickerOptions(videoCapableProviderModels)
                }
            }
        } header: {
            Text(L10n.ModelConfig.videoGenerationHeader)
        } footer: {
            Text(L10n.ModelConfig.videoProviderFooter)
        }
    }

    /// Provider+model combos that have video generation capabilities.
    private var videoCapableProviderModels: [ProviderModel] {
        allProviderModels.filter { pm in
            let caps = pm.provider.capabilities(for: pm.modelName)
            return caps.supportsVideoGeneration
        }
    }

    private var videoProviderBinding: Binding<String> {
        Binding(
            get: {
                guard let pid = agent.videoProviderId else { return "" }
                let override = agent.videoModelNameOverride
                if let override {
                    return "\(pid.uuidString):\(override)"
                }
                if let provider = allProviders.first(where: { $0.id == pid }) {
                    return "\(pid.uuidString):\(provider.modelName)"
                }
                return ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    agent.videoProviderId = nil
                    agent.videoModelNameOverride = nil
                    // Clear I2V when T2V is disabled
                    agent.i2vProviderId = nil
                    agent.i2vModelNameOverride = nil
                } else {
                    let parts = newValue.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let uid = UUID(uuidString: String(parts[0])) {
                        let modelName = String(parts[1])
                        agent.videoProviderId = uid
                        if let provider = allProviders.first(where: { $0.id == uid }),
                           modelName == provider.modelName {
                            agent.videoModelNameOverride = nil
                        } else {
                            agent.videoModelNameOverride = modelName
                        }
                    }
                }
                agent.updatedAt = Date()
                try? modelContext.save()
            }
        )
    }

    private var i2vProviderBinding: Binding<String> {
        Binding(
            get: {
                guard let pid = agent.i2vProviderId else { return "" }
                let override = agent.i2vModelNameOverride
                if let override {
                    return "\(pid.uuidString):\(override)"
                }
                if let provider = allProviders.first(where: { $0.id == pid }) {
                    return "\(pid.uuidString):\(provider.modelName)"
                }
                return ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    agent.i2vProviderId = nil
                    agent.i2vModelNameOverride = nil
                } else {
                    let parts = newValue.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let uid = UUID(uuidString: String(parts[0])) {
                        let modelName = String(parts[1])
                        agent.i2vProviderId = uid
                        if let provider = allProviders.first(where: { $0.id == uid }),
                           modelName == provider.modelName {
                            agent.i2vModelNameOverride = nil
                        } else {
                            agent.i2vModelNameOverride = modelName
                        }
                    }
                }
                agent.updatedAt = Date()
                try? modelContext.save()
            }
        )
    }

    // MARK: - Model Whitelist

    @ViewBuilder
    private var modelWhitelistSection: some View {
        Section {
            let currentWhitelist = agent.allowedModelIds
            let whitelistPMs = currentWhitelist.compactMap { idStr -> ProviderModel? in
                let parts = idStr.split(separator: ":", maxSplits: 1)
                guard parts.count == 2,
                      let uid = UUID(uuidString: String(parts[0])) else { return nil }
                let modelName = String(parts[1])
                guard let provider = allProviders.first(where: { $0.id == uid }) else { return nil }
                return ProviderModel(provider: provider, modelName: modelName)
            }

            if currentWhitelist.isEmpty {
                Text(L10n.ModelConfig.whitelistAllModels)
                    .foregroundStyle(.secondary)
            } else {
                let staleCount = currentWhitelist.count - whitelistPMs.count
                if staleCount > 0 {
                    whitelistWarningRow(
                        icon: "trash.circle.fill",
                        color: .orange,
                        text: L10n.ModelConfig.whitelistStaleWarning(staleCount)
                    )
                }

                if isPrimaryBlockedByWhitelist {
                    whitelistWarningRow(
                        icon: "exclamationmark.triangle.fill",
                        color: .red,
                        text: L10n.ModelConfig.whitelistMissingPrimary
                    )
                }

                if isSubAgentBlockedByWhitelist {
                    whitelistWarningRow(
                        icon: "exclamationmark.triangle.fill",
                        color: .orange,
                        text: L10n.ModelConfig.whitelistMissingSubAgent
                    )
                }

                ForEach(whitelistPMs) { pm in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(pm.provider.name).font(.body)
                            Text(pm.modelName).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            removeFromWhitelist(pm)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Menu {
                let existingIds = Set(currentWhitelist)
                let available = llmProviderModels.filter { !existingIds.contains($0.id) }
                let groups = groupedByProvider(available)
                if groups.count <= 1 {
                    ForEach(available) { pm in
                        Button(pm.modelName) { addToWhitelist(pm) }
                    }
                } else {
                    ForEach(groups, id: \.provider.id) { group in
                        Section(group.provider.name) {
                            ForEach(group.models) { pm in
                                Button(pm.modelName) { addToWhitelist(pm) }
                            }
                        }
                    }
                }
            } label: {
                Label(L10n.ModelConfig.addToWhitelist, systemImage: "plus.circle")
            }

            if !currentWhitelist.isEmpty {
                Button(L10n.ModelConfig.clearWhitelist) {
                    agent.allowedModelIds = []
                    agent.updatedAt = Date()
                    try? modelContext.save()
                }
                .font(.caption)
                .foregroundStyle(.red)
            }
        } header: {
            Text(L10n.ModelConfig.modelWhitelist)
        } footer: {
            Text(L10n.ModelConfig.whitelistFooter)
        }
    }

    private func whitelistWarningRow(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.body)
            Text(text)
                .font(.caption)
                .foregroundStyle(color)
        }
        .padding(.vertical, 4)
    }

    /// Returns the `providerId:modelName` key for the current primary model.
    private func resolvePrimaryModelId() -> String? {
        if let pid = agent.primaryProviderId,
           let provider = allProviders.first(where: { $0.id == pid }) {
            let model = agent.primaryModelNameOverride ?? provider.modelName
            return "\(pid.uuidString):\(model)"
        }
        // Global default
        if let globalDefault = allProviders.first(where: { $0.isDefault }) ?? allProviders.first {
            return "\(globalDefault.id.uuidString):\(globalDefault.modelName)"
        }
        return nil
    }

    /// Returns the `providerId:modelName` key for the sub-agent default model.
    private func resolveSubAgentModelId() -> String? {
        if let sid = agent.subAgentProviderId,
           let provider = allProviders.first(where: { $0.id == sid }) {
            let model = agent.subAgentModelNameOverride ?? provider.modelName
            return "\(sid.uuidString):\(model)"
        }
        // Inherits from primary
        return resolvePrimaryModelId()
    }

    private func addToWhitelist(_ pm: ProviderModel) {
        var list = agent.allowedModelIds
        let entry = pm.id
        guard !list.contains(entry) else { return }
        list.append(entry)
        agent.allowedModelIds = list
        agent.updatedAt = Date()
        try? modelContext.save()
    }

    private func removeFromWhitelist(_ pm: ProviderModel) {
        var list = agent.allowedModelIds
        list.removeAll { $0 == pm.id }
        agent.allowedModelIds = list
        agent.updatedAt = Date()
        try? modelContext.save()
    }

    // MARK: - Compression

    private var compressionSection: some View {
        Section {
            TokenCountRow(kind: .compression,
                          value: agent.compressionThreshold > 0 ? agent.compressionThreshold : nil,
                          defaultValue: ContextManager.compressionThreshold,
                          note: agent.compressionThreshold > 0 ? L10n.Request.agent : L10n.Request.app) { count in
                agent.compressionThreshold = count ?? 0
                agent.updatedAt = Date()
                try? modelContext.save()
            }
            .accessibilityIdentifier(AccessibilityID.Settings.compressionThreshold)
        } header: {
            Text(L10n.ModelConfig.contextCompression)
        } footer: {
            Text(L10n.ModelConfig.compressionFooter)
        }
    }
}
