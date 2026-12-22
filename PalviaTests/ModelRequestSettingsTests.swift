import XCTest
@testable import Palvia

final class ModelRequestSettingsTests: XCTestCase {
    private func verifyBodies(_ settings: ModelRequestSettings, file: StaticString = #filePath, line: UInt = #line) throws {
        let context = LLMAdapterContext(baseURL: "https://example.invalid/v1", apiKey: "")
        let adapter: LLMAPIAdapter
        switch settings.apiStyle {
        case .anthropic: adapter = AnthropicAdapter(context: context)
        case .openAIResponses: adapter = OpenAIResponsesAdapter(context: context)
        default: adapter = OpenAIAdapter(context: context)
        }
        for stream in [false, true] {
            let request = try adapter.buildRequest(settings: settings, messages: [.user("Hi")], tools: nil, stream: stream)
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let maxKey = settings.apiStyle == .openAIResponses ? "max_output_tokens" : "max_tokens"
            XCTAssertEqual(json["model"] as? String, settings.model, file: file, line: line)
            XCTAssertEqual(json["stream"] as? Bool, stream, file: file, line: line)
            XCTAssertEqual(json[maxKey] as? Int, settings.outputLimit, file: file, line: line)
            if let value = settings.temperature {
                XCTAssertEqual(json["temperature"] as? Double, value, file: file, line: line)
            } else {
                XCTAssertFalse(json.keys.contains("temperature"), file: file, line: line)
            }
            let effort = (json["reasoning"] as? [String: Any])?["effort"] as? String
                ?? (json["output_config"] as? [String: Any])?["effort"] as? String
                ?? json["reasoning_effort"] as? String
            XCTAssertEqual(effort, settings.effort, file: file, line: line)
        }
    }

    func testCatalogSupportSurvivesImportAndRefreshWithoutReplacingManualSettings() throws {
        let json = #"{"id":"custom","temperature":false,"reasoning":true,"limit":{"context":200000,"input":170000,"output":32000}}"#
        let imported = try JSONDecoder().decode(ModelsDevModel.self, from: Data(json.utf8)).capabilities()
        var caps = ModelCapabilities(thinkingLevel: .off, maxTokens: 5_000, maxContextTokens: 7_000, temperature: 0.35)
        caps.refreshCatalog(from: imported)
        let saved = try JSONDecoder().decode(ModelCapabilities.self, from: JSONEncoder().encode(caps))
        XCTAssertEqual(saved.catalogLimits?.input, 170_000)
        XCTAssertEqual(saved.catalogLimits?.context, 200_000)
        XCTAssertEqual(saved.catalogLimits?.output, 32_000)
        XCTAssertEqual(saved.temperature, 0.35)
        XCTAssertEqual(saved.thinkingLevel, .off)
        for style in APIStyle.llmCases {
            let settings = ModelRequestSettings(model: "custom", apiStyle: style, capabilities: saved,
                                                providerInput: 9_000, providerOutput: 4_096, providerTemperature: 0.8)
            XCTAssertEqual(settings.inputBudget, 7_000)
            XCTAssertEqual(settings.inputSource, .model)
            XCTAssertEqual(settings.outputLimit, 5_000)
            XCTAssertEqual(settings.outputSource, .model)
            XCTAssertEqual(settings.temperatureSource, .catalog)
            XCTAssertNil(settings.temperature)
            try verifyBodies(settings)
        }
    }

    func testUnknownModelInheritsProviderAndCanExplicitlyOmitTemperature() throws {
        var caps = try JSONDecoder().decode(ModelCapabilities.self, from: Data("{}".utf8))
        XCTAssertNil(caps.supportsTemperature)
        for style in APIStyle.llmCases {
            caps.omitTemperature = false
            let inherited = ModelRequestSettings(model: "o3rd-party", apiStyle: style, capabilities: caps,
                                                  providerOutput: 3_333, providerTemperature: 0.0)
            XCTAssertEqual(inherited.inputSource, .app)
            XCTAssertEqual(inherited.outputSource, .provider)
            XCTAssertEqual(inherited.temperatureSource, .provider)
            XCTAssertEqual(inherited.temperature, 0)
            try verifyBodies(inherited)
            caps.omitTemperature = true
            let saved = try JSONDecoder().decode(ModelCapabilities.self, from: JSONEncoder().encode(caps))
            let omitted = ModelRequestSettings(model: "custom", apiStyle: style, capabilities: saved,
                                                providerOutput: 4_096, providerTemperature: 0.7, overrides: .init(thinking: .medium))
            XCTAssertNil(omitted.temperature)
            XCTAssertEqual(omitted.temperatureSource, .model)
            try verifyBodies(omitted)
        }
    }

    func testKnownSamplingRestrictionsWithoutCatalog() throws {
        for model in ["o1", "openai/o3-mini", "o4-mini-2025-04-16", "gpt-5-mini", "gpt-5.4-pro",
                      "anthropic/claude-opus-4.7", "claude-opus-4-7", "claude-opus-4-8",
                      "claude-sonnet-4-7", "claude-mythos-preview"] {
            let style: APIStyle = model.contains("claude") ? .anthropic : .openAI
            for level in [ThinkingLevel.off, .high] {
                let settings = ModelRequestSettings(model: model, apiStyle: style, capabilities: .default,
                                                    providerOutput: 8_192, providerTemperature: 0.7, overrides: .init(thinking: level))
                XCTAssertNil(settings.temperature, model)
                XCTAssertEqual(settings.temperatureSource, .unsupported)
                try verifyBodies(settings)
            }
        }
    }

    func testAgentOverridesThinkingBeforeTemperatureIsResolved() throws {
        for style in [APIStyle.openAI, .openAIResponses] {
            let caps = ModelCapabilities(thinkingLevel: .high, temperature: 0.4)
            let inherited = ModelRequestSettings(model: "openai/gpt-5.4", apiStyle: style, capabilities: caps,
                                                 providerInput: 77_000, providerOutput: 4_096, providerTemperature: 0.7)
            XCTAssertEqual(inherited.inputSource, .provider)
            XCTAssertEqual(inherited.thinkingSource, .model)
            XCTAssertNil(inherited.temperature)
            XCTAssertEqual(inherited.temperatureSource, .thinking)
            try verifyBodies(inherited)
            let overridden = ModelRequestSettings(model: "openai/gpt-5.4", apiStyle: style, capabilities: caps,
                                                  providerOutput: 4_096, providerTemperature: 0.7, overrides: .init(thinking: .off))
            XCTAssertEqual(overridden.thinkingSource, .agent)
            XCTAssertNil(overridden.effort)
            XCTAssertEqual(overridden.temperature, 0.4)
            XCTAssertEqual(overridden.temperatureSource, .model)
            try verifyBodies(overridden)
        }
    }

    func testExplicitOmissionIsStillAttributedToTheModelWhenThinkingChanges() throws {
        var caps = ModelCapabilities(temperature: 0.45)
        caps.omitTemperature = true
        for level in [ThinkingLevel.off, .high] {
            let settings = ModelRequestSettings(model: "gpt-5.4", apiStyle: .openAIResponses,
                                                capabilities: caps, providerOutput: 4_096,
                                                providerTemperature: 0.7, overrides: .init(thinking: level))
            XCTAssertNil(settings.temperature)
            XCTAssertEqual(settings.temperatureSource, .model)
            try verifyBodies(settings)
        }
    }

    func testAgentOverridesWinOverModelPreferencesInBothRequestModes() throws {
        var caps = ModelCapabilities(maxTokens: 2_048, maxContextTokens: 16_000, temperature: 0.5)
        caps.omitTemperature = true
        for style in APIStyle.llmCases {
            let chosen = AgentRequestOverrides(inputBudget: 65_432, outputLimit: 5_001, temperature: .value(0))
            let settings = ModelRequestSettings(model: "shared", apiStyle: style, capabilities: caps,
                                                providerInput: 8_000, providerOutput: 1_024,
                                                providerTemperature: 0.8, overrides: chosen)
            XCTAssertEqual(settings.inputBudget, 65_432)
            XCTAssertEqual(settings.inputSource, .agent)
            XCTAssertEqual(settings.outputLimit, 5_001)
            XCTAssertEqual(settings.outputSource, .agent)
            XCTAssertEqual(settings.temperature, 0)
            XCTAssertEqual(settings.temperatureSource, .agent)
            try verifyBodies(settings)

            let omitted = ModelRequestSettings(model: "shared", apiStyle: style, capabilities: .default,
                                               providerOutput: 4_096, providerTemperature: 0.8,
                                               overrides: .init(temperature: .omit))
            XCTAssertNil(omitted.temperature)
            XCTAssertEqual(omitted.temperatureSource, .agent)
            try verifyBodies(omitted)
        }
    }

    func testAgentChoicesDoNotBypassModelAndProtocolConstraints() throws {
        var caps = ModelCapabilities(temperature: 0.9)
        caps.supportsTemperature = false
        let chosen = AgentRequestOverrides(outputLimit: 512, temperature: .value(0.25), thinking: .medium)
        let catalog = ModelRequestSettings(model: "custom", apiStyle: .openAI, capabilities: caps,
                                           providerOutput: 4_096, providerTemperature: 0.7, overrides: chosen)
        XCTAssertNil(catalog.temperature)
        XCTAssertEqual(catalog.temperatureSource, .catalog)
        XCTAssertEqual(catalog.temperatureOverride, .value(0.25))
        try verifyBodies(catalog)

        let reasoning = ModelRequestSettings(model: "gpt-5.4", apiStyle: .openAIResponses, capabilities: .default,
                                             providerOutput: 4_096, providerTemperature: 0.7, overrides: chosen)
        XCTAssertNil(reasoning.temperature)
        XCTAssertEqual(reasoning.temperatureSource, .thinking)
        try verifyBodies(reasoning)

        let manual = ModelRequestSettings(model: "claude-sonnet-4-5", apiStyle: .anthropic, capabilities: .default,
                                          providerOutput: 4_096, providerTemperature: 0.7, overrides: chosen)
        XCTAssertEqual(manual.configuredOutput, 512)
        XCTAssertEqual(manual.outputSource, .agent)
        XCTAssertEqual(manual.outputLimit, 10_241)
        XCTAssertEqual(manual.temperature, 1)
        XCTAssertEqual(manual.temperatureSource, .thinking)
        try verifyBodies(manual)
    }

    func testEffectiveEffortAndOutputIncludeProtocolAdjustments() throws {
        let manual = ModelRequestSettings(model: "claude-sonnet-4-5", apiStyle: .anthropic,
                                          capabilities: .default, providerOutput: 4_096,
                                          providerTemperature: 0.7, overrides: .init(thinking: .medium))
        XCTAssertEqual(manual.outputLimit, 10_241)
        XCTAssertEqual(manual.temperature, 1)
        XCTAssertEqual(manual.temperatureSource, .thinking)
        try verifyBodies(manual)
        let adaptive = ModelRequestSettings(model: "claude-sonnet-4-6", apiStyle: .anthropic,
                                            capabilities: .default, providerOutput: 4_096,
                                            providerTemperature: 0.7, overrides: .init(thinking: .xhigh))
        XCTAssertEqual(adaptive.requestedThinking, .xhigh)
        XCTAssertEqual(adaptive.thinkingLevel, .high)
        XCTAssertEqual(adaptive.outputLimit, 64_000)
        try verifyBodies(adaptive)
    }
}
