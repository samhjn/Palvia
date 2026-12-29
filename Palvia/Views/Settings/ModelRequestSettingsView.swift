import SwiftUI
import SwiftData

extension ModelRequestSettings.Source {
    var label: String {
        switch self {
        case .app: L10n.Request.app
        case .provider: L10n.Request.provider
        case .model: L10n.Request.model
        case .agent: L10n.Request.agent
        case .catalog: L10n.Request.noTemperature
        case .unsupported: L10n.Request.unsupported
        case .thinking: L10n.Request.thinking
        }
    }
}

extension ModelRequestSettings {
    var temperatureText: String {
        temperature?.formatted(.number.precision(.fractionLength(2))) ?? L10n.Request.omitted
    }

    var temperatureDetail: String {
        let reason = temperatureSource.label
        guard temperatureSource != .agent, case let .value(value) = temperatureOverride else { return reason }
        let requested = value.formatted(.number.precision(.fractionLength(2)))
        return "\(L10n.Request.agent) \(requested) · \(reason)"
    }

    var outputDetail: String {
        let source = outputSource.label
        guard configuredOutput != outputLimit else { return source }
        return "\(source) \(configuredOutput.formatted()) · \(L10n.Request.thinking)"
    }

    var thinkingValue: String {
        guard let level = thinkingLevel else { return L10n.Request.apiDefault }
        return level.displayName
    }

    var thinkingDetail: String {
        var parts = [thinkingSource.label]
        if thinkingLevel == nil && thinkingSource == .agent {
            parts.append(requestedThinking.displayName)
        } else if let level = thinkingLevel, level != requestedThinking {
            parts.append("\(requestedThinking.displayName) → \(level.displayName)")
        }
        if let budget = anthropicThinking?.budgetTokens {
            parts.append(L10n.Provider.tokenCount(budget))
        }
        return parts.joined(separator: " · ")
    }
}

/// Shared by the provider draft, agent routing preview, and the last accepted chat request.
struct ModelRequestSettingsView: View {
    let settings: ModelRequestSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Self.row(L10n.Provider.inputContextBudget, L10n.Provider.tokenCount(settings.inputBudget),
                     settings.inputSource.label)
            Self.row(L10n.Provider.outputTokenLimit, L10n.Provider.tokenCount(settings.outputLimit), settings.outputDetail)
            Self.row(L10n.Request.temperature, settings.temperatureText, settings.temperatureDetail)
                .accessibilityIdentifier(AccessibilityID.Settings.resolvedTemperature)
            Self.row(L10n.ModelConfig.thinkingLevel, settings.thinkingValue, settings.thinkingDetail)

            modelDetails
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    var modelDetails: some View {
        if !settings.capabilities.supportsToolUse {
            Text(L10n.ModelConfig.noToolUse(settings.model))
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if let limits = settings.capabilities.catalogLimits,
           limits.context != nil || limits.input != nil || limits.output != nil {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.Request.reference)
                if let context = limits.context {
                    LabeledContent(L10n.Request.context, value: L10n.Provider.tokenCount(context))
                }
                if let input = limits.input {
                    LabeledContent(L10n.Request.input, value: L10n.Provider.tokenCount(input))
                }
                if let output = limits.output {
                    LabeledContent(L10n.Request.output, value: L10n.Provider.tokenCount(output))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    static func row(_ title: String, _ value: String, _ detail: String) -> some View {
        LabeledContent {
            Text(value).monospacedDigit().foregroundStyle(.primary)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

struct AgentRequestSettingsSection: View {
    let agent: Agent
    let isAgentEditor: Bool
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        let router = ModelRouter(modelContext: modelContext)
        let chain = router.resolveProviderChainWithModels(for: agent)
        Section {
            if chain.isEmpty {
                Text(agent.allowedModelIds.isEmpty ? L10n.ModelConfig.noModels : L10n.ChatError.whitelistBlocked)
                    .foregroundStyle(.red)
            }
            ForEach(Array(chain.enumerated()), id: \.offset) { index, entry in
                let name = entry.modelName ?? entry.provider.modelName
                let settings = ModelRequestSettings(provider: entry.provider, model: name,
                                                    overrides: agent.requestOverrides)
                if index == 0 && isAgentEditor {
                    routeLabel(name, provider: entry.provider, role: L10n.ModelConfig.primaryModel)
                    AgentRequestEditor(agent: agent, provider: entry.provider, settings: settings)
                    ModelRequestSettingsView(settings: settings).modelDetails
                } else if index == 0 {
                    VStack(alignment: .leading, spacing: 10) {
                        routeLabel(name, provider: entry.provider, role: L10n.ModelConfig.primaryModel)
                        Divider()
                        ModelRequestSettingsView(settings: settings)
                    }
                    .padding(.vertical, 4)
                } else {
                    DisclosureGroup {
                        ModelRequestSettingsView(settings: settings)
                    } label: {
                        routeLabel(name, provider: entry.provider, role: L10n.ModelConfig.fallback)
                    }
                }
            }
            if isAgentEditor {
                if let id = agent.subAgentProviderId, let provider = router.providerById(id) {
                    subAgentRow(provider, agent.subAgentModelNameOverride ?? provider.modelName)
                } else if let primary = chain.first {
                    subAgentRow(primary.provider, primary.modelName ?? primary.provider.modelName)
                }
            }
        } header: {
            Text(isAgentEditor ? L10n.Request.title : L10n.Request.next)
        } footer: {
            if !chain.isEmpty { Text(isAgentEditor ? L10n.Request.agentNote : L10n.Request.sourceNote) }
        }
    }

    private func routeLabel(_ name: String, provider: LLMProvider, role: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.body.weight(.medium))
            Text("\(role) · \(provider.name)").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func subAgentRow(_ provider: LLMProvider, _ name: String) -> some View {
        if !agent.allowedModelIds.isEmpty && !agent.allowedModelIds.contains("\(provider.id.uuidString):\(name)") {
            routeLabel(name, provider: provider, role: L10n.ModelConfig.subAgent)
            Text(L10n.ModelConfig.whitelistMissingSubAgent).font(.caption).foregroundStyle(.red)
        } else {
            // A new sub-agent inherits the model, not its parent's thinking override.
            DisclosureGroup {
                ModelRequestSettingsView(settings: ModelRequestSettings(provider: provider, model: name))
            } label: {
                routeLabel(name, provider: provider, role: L10n.ModelConfig.subAgent)
            }
        }
    }
}
