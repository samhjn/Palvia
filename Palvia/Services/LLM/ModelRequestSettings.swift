import Foundation

/// Capture one agent's choices before starting a request. Each attempt resolves
/// inherited fields against its own model and applies its own API restrictions.
struct AgentRequestOverrides: Equatable, Sendable {
    enum Temperature: Equatable, Sendable {
        case inherit, omit, value(Double)
    }

    var inputBudget: Int?
    var outputLimit: Int?
    var temperature: Temperature = .inherit
    var thinking: ThinkingLevel?
}

/// The parameters Palvia will send for one model attempt. This value contains
/// no credentials and can be shown in previews or retained after a fallback.
struct ModelRequestSettings {
    enum Source {
        case app, provider, model, agent, catalog, unsupported, thinking
    }

    let model: String
    let apiStyle: APIStyle
    let capabilities: ModelCapabilities
    let inputBudget: Int
    let inputSource: Source
    let configuredOutput: Int
    let outputLimit: Int
    let outputSource: Source
    let temperatureOverride: AgentRequestOverrides.Temperature
    let temperature: Double?
    let temperatureSource: Source
    let requestedThinking: ThinkingLevel
    let thinkingSource: Source
    let effort: String?
    let anthropicThinking: AnthropicThinking?
    let openAIThinking: OpenAIThinkingSwitch?

    /// A missing effort on OpenAI leaves reasoning at the endpoint default.
    var thinkingLevel: ThinkingLevel? {
        if !requestedThinking.isEnabled {
            return anthropicThinking == nil && openAIThinking == nil ? nil : .off
        }
        return effort.flatMap(ThinkingLevel.init(rawValue:)) ?? requestedThinking
    }

    init(provider: LLMProvider, model: String, overrides: AgentRequestOverrides = .init()) {
        self.init(model: model, apiStyle: provider.apiStyle, capabilities: provider.capabilities(for: model),
                  providerInput: provider.maxContextTokens, providerOutput: provider.maxTokens,
                  providerTemperature: provider.temperature, overrides: overrides)
    }

    /// Also accepts the unsaved values in the provider editor.
    init(model: String, apiStyle: APIStyle, capabilities: ModelCapabilities,
         providerInput: Int? = nil, providerOutput: Int, providerTemperature: Double,
         overrides: AgentRequestOverrides = .init()) {
        self.model = model
        self.apiStyle = apiStyle
        self.capabilities = capabilities
        if let count = overrides.inputBudget, count > 0 {
            (inputBudget, inputSource) = (count, .agent)
        } else if let count = capabilities.maxContextTokens, count > 0 {
            (inputBudget, inputSource) = (count, .model)
        } else if let count = providerInput, count > 0 {
            (inputBudget, inputSource) = (count, .provider)
        } else {
            (inputBudget, inputSource) = (ContextManager.defaultMaxTokens, .app)
        }

        let level = overrides.thinking ?? capabilities.thinkingLevel
        requestedThinking = level
        thinkingSource = overrides.thinking == nil ? .model : .agent
        let support = EffortLevelSupport.forModel(model, apiStyle: apiStyle)
        if let limit = overrides.outputLimit, limit > 0 {
            (configuredOutput, outputSource) = (limit, .agent)
        } else if let limit = capabilities.maxTokens {
            (configuredOutput, outputSource) = (limit, .model)
        } else {
            (configuredOutput, outputSource) = (providerOutput, .provider)
        }

        if apiStyle == .anthropic {
            let strategy = AnthropicThinkingStrategy.resolve(for: model)
            openAIThinking = nil
            if !level.isEnabled {
                // Some Anthropic-compatible endpoints default to thinking on.
                anthropicThinking = .disabled
                effort = support.supportsEffort ? "low" : nil
                outputLimit = configuredOutput
            } else {
                switch strategy {
                case .manual, .manualWithEffort:
                    anthropicThinking = .enabled(budget: level.anthropicBudgetTokens)
                    outputLimit = max(configuredOutput, level.anthropicBudgetTokens + 1)
                case .adaptive, .effortSwitch:
                    anthropicThinking = strategy == .adaptive
                        ? .adaptive : AnthropicThinking(type: "enabled", budgetTokens: nil)
                    // Preserve Palvia's existing extra room for high-effort requests.
                    outputLimit = level >= .xhigh ? max(configuredOutput, 64_000) : configuredOutput
                }
                if !support.supportsEffort {
                    effort = nil
                } else if (level == .xhigh && !support.supportsXHigh) || (level == .max && !support.supportsMax) {
                    effort = ThinkingLevel.high.rawValue
                } else {
                    effort = level.anthropicEffort
                }
            }
        } else {
            anthropicThinking = nil
            outputLimit = configuredOutput
            if apiStyle == .openAI && support.supportsExplicitThinkingSwitch {
                openAIThinking = level.isEnabled ? .enabled : .disabled
                effort = level.anthropicEffort
            } else {
                openAIThinking = nil
                effort = level.openAIReasoningEffort
            }
        }

        // A model's manual omission is a preference. An unsupported parameter
        // must stay out of JSON even if an agent explicitly requested a number.
        temperatureOverride = overrides.temperature
        let restriction = Self.temperatureRestriction(model: model, thinking: level.isEnabled)
        if capabilities.supportsTemperature == false {
            (temperature, temperatureSource) = (nil, .catalog)
        } else if restriction == .unsupported {
            (temperature, temperatureSource) = (nil, .unsupported)
        } else if overrides.temperature == .omit {
            (temperature, temperatureSource) = (nil, .agent)
        } else if overrides.temperature == .inherit && capabilities.omitTemperature {
            (temperature, temperatureSource) = (nil, .model)
        } else if restriction == .thinking {
            (temperature, temperatureSource) = (nil, .thinking)
        } else if apiStyle == .anthropic && level.isEnabled {
            (temperature, temperatureSource) = (1, .thinking)
        } else if case let .value(value) = overrides.temperature {
            (temperature, temperatureSource) = (value, .agent)
        } else if let value = capabilities.temperature {
            (temperature, temperatureSource) = (value, .model)
        } else {
            (temperature, temperatureSource) = (providerTemperature, .provider)
        }
    }

    /// Manual entries and older imports have no capability metadata. Match
    /// model IDs at component boundaries so an unrelated custom alias keeps
    /// its existing behaviour. Provider prefixes and dated snapshots are common.
    private static func temperatureRestriction(model: String, thinking: Bool) -> Source? {
        let name = model.lowercased().split(separator: "/").last?.split(separator: ":").first.map(String.init) ?? ""
        func matches(_ family: String) -> Bool { name == family || name.hasPrefix(family + "-") }
        if matches("o1") || matches("o3") || matches("o4") { return .unsupported }
        if matches("gpt-5") || name.hasPrefix("gpt-5.") {
            // GPT-5.1/5.2/5.4 accept sampling only without reasoning. The
            // original GPT-5, Pro and Codex variants don't have that default.
            if (matches("gpt-5.1") || matches("gpt-5.2") || matches("gpt-5.4")),
               !name.contains("-pro"), !name.contains("-codex") {
                return thinking ? .thinking : nil
            }
            return .unsupported
        }
        if matches("claude-mythos") { return .unsupported }
        if let version = ClaudeModelInfo.version(of: name), (version.major, version.minor) >= (4, 7) {
            return .unsupported
        }
        return nil
    }
}
