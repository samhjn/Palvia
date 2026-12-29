import XCTest
import SwiftData
@testable import Palvia

final class TokenCountInputTests: XCTestCase {
    func testContextBudgetAcceptsPositiveCountsIndependentlyOfOutputRange() {
        XCTAssertEqual(TokenCountInput.contextBudget("128"), 128)
        XCTAssertEqual(TokenCountInput.contextBudget("２６２，１４４"), 262_144)
        XCTAssertEqual(TokenCountInput.contextBudget("1,000,000"), 1_000_000)
        for invalid in ["", "0", "-1", "1.5", "64k", "1,0", String(repeating: "1", count: 50)] {
            XCTAssertNil(TokenCountInput.contextBudget(invalid))
        }
    }

    func testOutputLimitAcceptsBoundsAndExactNonStepperValues() {
        XCTAssertEqual(TokenCountInput.outputLimit("256"), 256)
        XCTAssertEqual(TokenCountInput.outputLimit("5001"), 5_001)
        XCTAssertEqual(TokenCountInput.outputLimit("８，１９２"), 8_192)
        XCTAssertEqual(TokenCountInput.outputLimit(" 128,000\n"), 128_000)
    }

    func testOutputLimitRejectsInvalidDraftsInsteadOfRoundingOrClamping() {
        for text in ["", " ", "0", "255", "128001", "-512", "4096.5", "4k", "1,2,34",
                     "2 048", "4,096,", "x4096", String(repeating: "9", count: 80)] {
            XCTAssertNil(TokenCountInput.outputLimit(text), text)
        }
    }

    func testCompressionThresholdUsesItsOwnMinimumAndAllowsLargeValues() {
        XCTAssertNil(TokenCountInput.compressionThreshold("999"))
        XCTAssertEqual(TokenCountInput.compressionThreshold("1000"), 1_000)
        XCTAssertEqual(TokenCountInput.compressionThreshold("1,000,000"), 1_000_000)
    }
}

/// Reject the primary after checking its serialized tools. The fallback succeeds
/// only if its own request can be parsed, in both streaming and ordinary mode.
private final class ToolFailoverURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let body: Any
            if let data = request.httpBody {
                body = try JSONSerialization.jsonObject(with: data)
            } else {
                let input = try XCTUnwrap(request.httpBodyStream)
                input.open()
                defer { input.close() }
                body = try JSONSerialization.jsonObject(with: input, options: [])
            }
            let json = try XCTUnwrap(body as? [String: Any])
            let model = try XCTUnwrap(json["model"] as? String)
            let tools = json["tools"] as? [[String: Any]]
            let names = tools?.compactMap { ($0["function"] as? [String: Any])?["name"] as? String } ?? []
            XCTAssertEqual(names.contains("browser_screenshot"), model.hasSuffix("-vision"), model)
            XCTAssertEqual(names.contains("browser_wait"), !model.hasSuffix("-disabled"), model)
            if model.hasSuffix("-disabled") { XCTAssertNil(json["tools"]) }

            let primary = model.hasPrefix("primary-")
            let streaming = json["stream"] as? Bool == true
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: primary ? 503 : 200,
                                                        httpVersion: "HTTP/1.1", headerFields: nil))
            let success = streaming ? "data: [DONE]\n\n" :
                #"{"id":"ok","choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}"#
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((primary ? "unavailable" : success).utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            XCTFail("Could not inspect the model request: \(error)")
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

final class LLMProviderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    @MainActor
    override func setUp() {
        super.setUp()
        let schema = Schema([Agent.self, LLMProvider.self, Session.self, AgentConfig.self,
                             CodeSnippet.self, CronJob.self, InstalledSkill.self, Skill.self,
                             Message.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: schema, configurations: [config])
        context = ModelContext(container)
    }

    override func tearDown() {
        container = nil
        context = nil
        super.tearDown()
    }

    // MARK: - Init Defaults

    @MainActor
    func testDefaultInit() {
        let provider = LLMProvider(name: "Test Provider")
        XCTAssertEqual(provider.name, "Test Provider")
        XCTAssertEqual(provider.endpoint, "https://api.openai.com/v1")
        XCTAssertEqual(provider.modelName, "gpt-5.4")
        XCTAssertFalse(provider.isDefault)
        XCTAssertEqual(provider.maxTokens, 4096)
        XCTAssertEqual(provider.temperature, 0.7)
        XCTAssertEqual(provider.apiStyle, .openAI)
        XCTAssertTrue(provider.apiKey.isEmpty)
    }

    @MainActor
    func testContextBudgetDefaultsAndPersistsIndependentlyOfOutput() throws {
        let provider = LLMProvider(name: "Context", modelName: "primary", maxTokens: 5_001)
        provider.modelCapabilitiesJSON = #"{"primary":{"maxTokens":8192}}"#
        let service = LLMService(provider: provider)
        XCTAssertEqual(service.requestSettings.inputBudget, 32_000)
        XCTAssertEqual(service.requestSettings.outputLimit, 8_192)

        provider.maxContextTokens = 96_123
        provider.setCapabilities(ModelCapabilities(maxContextTokens: 1_000_000), for: "long")
        context.insert(provider)
        try context.save()

        let fresh = ModelContext(container)
        let saved = try XCTUnwrap(fresh.fetch(FetchDescriptor<LLMProvider>()).first)
        let primary = LLMService(provider: saved)
        let other = LLMService(provider: saved, modelNameOverride: "long")
        XCTAssertEqual(primary.requestSettings.inputBudget, 96_123)
        XCTAssertEqual(primary.requestSettings.outputLimit, 8_192)
        XCTAssertEqual(other.requestSettings.inputBudget, 1_000_000)
        XCTAssertEqual(other.requestSettings.outputLimit, 5_001)
        saved.setCapabilities(.default, for: "long")
        XCTAssertEqual(other.requestSettings.inputBudget, 96_123)
        saved.maxContextTokens = nil
        XCTAssertEqual(other.requestSettings.inputBudget, ContextManager.defaultMaxTokens)
    }

    @MainActor
    func testAgentsSharingAModelPersistTheirOwnOverridesAndResetIndependently() throws {
        let provider = LLMProvider(name: "Shared", modelName: "shared", maxTokens: 2_048, temperature: 0.7)
        let defaults = ModelCapabilities(maxTokens: 8_192, maxContextTokens: 32_000, temperature: 0.5)
        provider.setCapabilities(defaults, for: "shared")
        let writer = Agent(name: "Writer")
        let reviewer = Agent(name: "Reviewer")
        writer.primaryProviderId = provider.id
        reviewer.primaryProviderId = provider.id
        XCTAssertEqual(reviewer.requestOverrides, .init())
        writer.inputBudgetOverride = 32_000 // Equal to today's default, intentionally pinned.
        writer.outputLimitOverride = 13_579
        writer.temperatureOverride = .value(0)
        reviewer.temperatureOverride = .omit
        context.insert(provider)
        context.insert(writer)
        context.insert(reviewer)
        try context.save()

        let fresh = ModelContext(container)
        let agents = try fresh.fetch(FetchDescriptor<Agent>())
        let one = try XCTUnwrap(agents.first { $0.name == "Writer" })
        let two = try XCTUnwrap(agents.first { $0.name == "Reviewer" })
        let shared = try XCTUnwrap(fresh.fetch(FetchDescriptor<LLMProvider>()).first)
        func settings(_ agent: Agent) -> ModelRequestSettings {
            LLMService(provider: shared, overrides: agent.requestOverrides).requestSettings
        }
        XCTAssertEqual(settings(one).inputSource, .agent)
        XCTAssertEqual(settings(one).outputLimit, 13_579)
        XCTAssertEqual(settings(one).temperature, 0)
        XCTAssertEqual(settings(two).temperatureSource, .agent)
        XCTAssertNil(settings(two).temperature)
        XCTAssertEqual(shared.capabilities(for: "shared"), defaults)

        shared.setCapabilities(ModelCapabilities(maxContextTokens: 75_000), for: "shared")
        XCTAssertEqual(settings(one).inputBudget, 32_000)
        XCTAssertEqual(settings(two).inputBudget, 75_000)
        XCTAssertEqual(settings(two).outputLimit, 2_048)
        one.inputBudgetOverride = nil
        XCTAssertEqual(settings(one).inputBudget, 75_000)
        XCTAssertEqual(settings(one).outputLimit, 13_579)
        one.outputLimitOverride = nil
        two.temperatureOverride = .inherit
        XCTAssertEqual(settings(one).outputSource, .provider)
        XCTAssertEqual(settings(one).temperature, 0)
        XCTAssertEqual(settings(two).temperature, 0.7)
        XCTAssertEqual(two.requestOverrides, .init())
    }

    @MainActor
    func testAgentOverridesApplyToEachAttemptAndRespectFallbackRestrictions() async throws {
        let provider = LLMProvider(name: "Offline", endpoint: "test-only://offline", modelName: "primary")
        provider.setCapabilities(ModelCapabilities(maxContextTokens: 88_000), for: "primary")
        let agent = Agent(name: "Shared")
        agent.primaryProviderId = provider.id
        agent.fallbackProviderIds = [provider.id]
        agent.fallbackModelNames = ["o3-mini"]
        agent.inputBudgetOverride = 9_000
        agent.outputLimitOverride = 3_579
        agent.temperatureOverride = .value(0.35)
        context.insert(provider)
        context.insert(agent)
        try context.save()

        let router = ModelRouter(modelContext: context)
        var attempts: [ModelRequestSettings] = []
        func messages(for settings: ModelRequestSettings) -> [LLMChatMessage] {
            attempts.append(settings)
            return [.user("Request")]
        }
        for streaming in [true, false] {
            attempts.removeAll()
            if streaming {
                _ = try? await router.chatCompletionStreamWithFailover(agent: agent, messages: messages(for:))
            } else {
                _ = try? await router.chatCompletionWithFailover(agent: agent, messages: messages(for:))
            }
            XCTAssertEqual(attempts.map(\.model), ["primary", "o3-mini"])
            XCTAssertEqual(attempts.map(\.inputBudget), [9_000, 9_000])
            XCTAssertEqual(attempts.map(\.outputLimit), [3_579, 3_579])
            XCTAssertEqual(attempts.map(\.temperature), [0.35, nil])
            XCTAssertEqual(attempts.map(\.temperatureSource), [.agent, .unsupported])
        }
    }

    @MainActor
    func testFailoverUsesAttemptToolsForRequestsAndAccounting() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ToolFailoverURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let router = ModelRouter(modelContext: context, urlSession: session)
        let provider = LLMProvider(name: "Offline", endpoint: "https://tools.invalid/v1", modelName: "primary-text")
        let agent = Agent(name: "Tools")
        agent.primaryProviderId = provider.id
        agent.fallbackProviderIds = [provider.id]
        context.insert(provider)
        context.insert(agent)

        for (primary, fallback) in [("text", "vision"), ("vision", "text"), ("vision", "disabled")] {
            let first = "primary-" + primary
            let second = "fallback-" + fallback
            provider.setCapabilities(ModelCapabilities(supportsVision: primary == "vision"), for: first)
            provider.setCapabilities(ModelCapabilities(supportsVision: fallback != "text",
                                                       supportsToolUse: fallback != "disabled"), for: second)
            agent.primaryModelNameOverride = first
            agent.fallbackModelNames = [second]
            try context.save()
            let expected: [String] = fallback == "disabled" ? [] :
                ToolDefinitions.tools(for: agent, supportsVision: fallback == "vision").map(\.function.name)
            for streaming in [true, false] {
                var attempts: [String] = []
                func messages(for settings: ModelRequestSettings) -> [LLMChatMessage] {
                    attempts.append(settings.model)
                    return [.user("Hello")]
                }
                let sent: [LLMToolDefinition]
                if streaming {
                    let result = try await router.chatCompletionStreamWithFailover(agent: agent, messages: messages(for:))
                    result.cancel()
                    sent = result.tools
                } else {
                    let result = try await router.chatCompletionWithFailover(agent: agent, messages: messages(for:))
                    sent = result.tools
                }
                XCTAssertEqual(attempts, [first, second])
                XCTAssertTrue(router.failoverOccurred)
                XCTAssertEqual(sent.map(\.function.name), expected)
            }
        }
    }

    @MainActor
    func testFailoverRebuildsHistoryWithEachModelsBudget() async throws {
        // Unsupported scheme makes both requests fail locally, without reaching a server.
        let provider = LLMProvider(name: "Offline", endpoint: "test-only://offline",
                                   modelName: "long", maxContextTokens: 64_000)
        provider.setCapabilities(ModelCapabilities(maxContextTokens: 8_000), for: "short")
        let agent = Agent(name: "Test")
        agent.primaryProviderId = provider.id
        agent.primaryModelNameOverride = "short"
        agent.fallbackProviderIds = [provider.id]
        agent.fallbackModelNames = ["long"]
        let session = Session(title: "History")
        let first = Message(role: .user, content: "earlier", tokenEstimate: 34_000)
        let latest = Message(role: .user, content: "latest", tokenEstimate: 1_000)
        latest.timestamp = first.timestamp.addingTimeInterval(1)
        session.messages = [first, latest]
        context.insert(provider)
        context.insert(session)
        context.insert(agent)
        try context.save()

        let router = ModelRouter(modelContext: context)
        var attempts: [[String]] = []
        func messages(for settings: ModelRequestSettings) -> [LLMChatMessage] {
            let window = ChatViewModel.prepareContext(for: settings, session: session, systemPrompt: "system").messages
            attempts.append(window.compactMap(\.content))
            return window
        }
        let expected = [["system", "latest"], ["system", "earlier", "latest"]]
        _ = try? await router.chatCompletionStreamWithFailover(agent: agent, messages: messages(for:))
        XCTAssertEqual(attempts, expected)
        attempts.removeAll()
        _ = try? await router.chatCompletionWithFailover(agent: agent, messages: messages(for:))
        XCTAssertEqual(attempts, expected)
        XCTAssertEqual(session.messages.count, 2)
    }

    @MainActor
    func testCustomInit() {
        let provider = LLMProvider(
            name: "Anthropic",
            endpoint: "https://api.anthropic.com/v1",
            apiKey: "sk-ant-xxx",
            modelName: "claude-3-opus",
            isDefault: true,
            maxTokens: 8192,
            temperature: 0.5
        )
        XCTAssertEqual(provider.name, "Anthropic")
        XCTAssertEqual(provider.endpoint, "https://api.anthropic.com/v1")
        XCTAssertEqual(provider.apiKey, "sk-ant-xxx")
        XCTAssertEqual(provider.modelName, "claude-3-opus")
        XCTAssertTrue(provider.isDefault)
        XCTAssertEqual(provider.maxTokens, 8192)
        XCTAssertEqual(provider.temperature, 0.5)
    }

    // MARK: - API Style

    @MainActor
    func testAPIStyleOpenAI() {
        let provider = LLMProvider(name: "OpenAI")
        XCTAssertEqual(provider.apiStyle, .openAI)
        XCTAssertEqual(provider.apiStyleRaw, "openai")
    }

    @MainActor
    func testAPIStyleAnthropic() {
        let provider = LLMProvider(name: "Anthropic")
        provider.apiStyle = .anthropic
        XCTAssertEqual(provider.apiStyle, .anthropic)
        XCTAssertEqual(provider.apiStyleRaw, "anthropic")
    }

    @MainActor
    func testAPIStyleDisplayNames() {
        // Display names come from L10n; just verify they're non-empty and distinct
        XCTAssertFalse(APIStyle.openAI.displayName.isEmpty)
        XCTAssertFalse(APIStyle.openAIResponses.displayName.isEmpty)
        XCTAssertFalse(APIStyle.anthropic.displayName.isEmpty)
        XCTAssertNotEqual(APIStyle.openAI.displayName, APIStyle.anthropic.displayName)
        XCTAssertNotEqual(APIStyle.openAI.displayName, APIStyle.openAIResponses.displayName)
    }

    @MainActor
    func testAPIStyleCodable() throws {
        for style in APIStyle.allCases {
            let data = try JSONEncoder().encode(style)
            let decoded = try JSONDecoder().decode(APIStyle.self, from: data)
            XCTAssertEqual(decoded, style)
        }
    }

    // MARK: - Model Capabilities

    @MainActor
    func testDefaultCapabilities() {
        let caps = ModelCapabilities.default
        XCTAssertFalse(caps.supportsVision)
        XCTAssertTrue(caps.supportsToolUse)
        XCTAssertFalse(caps.supportsImageGeneration)
        XCTAssertFalse(caps.supportsReasoning)
    }

    @MainActor
    func testCapabilitiesFallbackToInferred() {
        let provider = LLMProvider(name: "Test")

        // Unknown model with no per-model entry falls back to inferred defaults
        let caps = provider.capabilities(for: "some-model")
        XCTAssertFalse(caps.supportsVision, "Unknown model should not infer vision")
        XCTAssertTrue(caps.supportsToolUse, "Default should support tool use")
        XCTAssertFalse(caps.supportsImageGeneration)

        // Known model name should get inferred capabilities
        let gptCaps = provider.capabilities(for: "gpt-4o")
        XCTAssertTrue(gptCaps.supportsVision, "GPT-4o should infer vision")
    }

    @MainActor
    func testSetAndGetModelCapabilities() {
        let provider = LLMProvider(name: "Test")
        let caps = ModelCapabilities(
            supportsVision: true,
            supportsToolUse: true,
            supportsImageGeneration: false,
            supportsReasoning: true
        )
        provider.setCapabilities(caps, for: "claude-3-opus")

        let retrieved = provider.capabilities(for: "claude-3-opus")
        XCTAssertEqual(retrieved, caps)
    }

    @MainActor
    func testModelCapabilitiesMultipleModels() {
        let provider = LLMProvider(name: "Multi")
        let caps1 = ModelCapabilities(supportsVision: true, supportsToolUse: true)
        let caps2 = ModelCapabilities(supportsVision: false, supportsToolUse: false)

        provider.setCapabilities(caps1, for: "model-a")
        provider.setCapabilities(caps2, for: "model-b")

        XCTAssertEqual(provider.capabilities(for: "model-a"), caps1)
        XCTAssertEqual(provider.capabilities(for: "model-b"), caps2)
    }

    @MainActor
    func testModelCapabilitiesOverwrite() {
        let provider = LLMProvider(name: "Test")
        let caps1 = ModelCapabilities(supportsVision: false)
        let caps2 = ModelCapabilities(supportsVision: true)

        provider.setCapabilities(caps1, for: "model-x")
        provider.setCapabilities(caps2, for: "model-x")

        XCTAssertEqual(provider.capabilities(for: "model-x").supportsVision, true)
    }

    @MainActor
    func testModelCapabilitiesCodableRoundTrip() throws {
        let caps = ModelCapabilities(
            supportsVision: true,
            supportsToolUse: false,
            supportsImageGeneration: true,
            supportsReasoning: true
        )
        let data = try JSONEncoder().encode(caps)
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
        XCTAssertEqual(decoded, caps)
    }

    // MARK: - Thinking Level

    func testThinkingLevelDefaults() {
        let caps = ModelCapabilities.default
        XCTAssertEqual(caps.thinkingLevel, .off)
        XCTAssertFalse(caps.thinkingLevel.isEnabled)
    }

    func testThinkingLevelExplicitValue() {
        let caps = ModelCapabilities(supportsReasoning: true, thinkingLevel: .high)
        XCTAssertEqual(caps.thinkingLevel, .high)
        XCTAssertTrue(caps.thinkingLevel.isEnabled)
    }

    func testThinkingLevelCodableRoundTrip() throws {
        for level in ThinkingLevel.allCases {
            let caps = ModelCapabilities(thinkingLevel: level)
            let data = try JSONEncoder().encode(caps)
            let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
            XCTAssertEqual(decoded.thinkingLevel, level,
                           "ThinkingLevel.\(level.rawValue) should survive encode/decode")
        }
    }

    func testThinkingLevelMigrationFromLegacyData() throws {
        // Simulate old persisted JSON that has supportsReasoning but no thinkingLevel key
        let legacyJSON = """
        {"supportsVision":false,"supportsToolUse":true,"supportsImageGeneration":false,"supportsReasoning":true}
        """
        let data = legacyJSON.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
        XCTAssertEqual(decoded.thinkingLevel, .medium,
                       "Legacy supportsReasoning=true should migrate to .medium")
        XCTAssertTrue(decoded.supportsReasoning)
    }

    func testThinkingLevelMigrationNoReasoning() throws {
        let legacyJSON = """
        {"supportsVision":true,"supportsToolUse":true,"supportsImageGeneration":false,"supportsReasoning":false}
        """
        let data = legacyJSON.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
        XCTAssertEqual(decoded.thinkingLevel, .off,
                       "Legacy supportsReasoning=false should stay .off")
    }

    func testThinkingLevelComparable() {
        XCTAssertTrue(ThinkingLevel.off < ThinkingLevel.low)
        XCTAssertTrue(ThinkingLevel.low < ThinkingLevel.medium)
        XCTAssertTrue(ThinkingLevel.medium < ThinkingLevel.high)
        XCTAssertFalse(ThinkingLevel.high < ThinkingLevel.off)
    }

    func testThinkingLevelAnthropicBudget() {
        XCTAssertEqual(ThinkingLevel.off.anthropicBudgetTokens, 0)
        XCTAssertEqual(ThinkingLevel.low.anthropicBudgetTokens, 2048)
        XCTAssertEqual(ThinkingLevel.medium.anthropicBudgetTokens, 10240)
        XCTAssertEqual(ThinkingLevel.high.anthropicBudgetTokens, 32768)
    }

    func testThinkingLevelOpenAIReasoningEffort() {
        XCTAssertNil(ThinkingLevel.off.openAIReasoningEffort)
        XCTAssertEqual(ThinkingLevel.low.openAIReasoningEffort, "low")
        XCTAssertEqual(ThinkingLevel.medium.openAIReasoningEffort, "medium")
        XCTAssertEqual(ThinkingLevel.high.openAIReasoningEffort, "high")
    }

    @MainActor
    func testThinkingLevelPerModelPersistence() {
        let provider = LLMProvider(name: "Test")
        let caps = ModelCapabilities(
            supportsVision: true,
            supportsReasoning: true,
            thinkingLevel: .high
        )
        provider.setCapabilities(caps, for: "claude-opus-4-6")

        let retrieved = provider.capabilities(for: "claude-opus-4-6")
        XCTAssertEqual(retrieved.thinkingLevel, .high)
        XCTAssertTrue(retrieved.supportsReasoning)
    }

    // MARK: - Per-model Parameters

    func testPerModelParametersDefaultNil() {
        let caps = ModelCapabilities.default
        XCTAssertNil(caps.maxTokens)
        XCTAssertNil(caps.temperature)
    }

    func testPerModelParametersExplicit() {
        let caps = ModelCapabilities(maxTokens: 8192, temperature: 0.3)
        XCTAssertEqual(caps.maxTokens, 8192)
        XCTAssertEqual(caps.temperature, 0.3)
    }

    func testPerModelParametersCodableRoundTrip() throws {
        let caps = ModelCapabilities(
            supportsVision: true,
            thinkingLevel: .medium,
            maxTokens: 16384,
            temperature: 0.5
        )
        let data = try JSONEncoder().encode(caps)
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
        XCTAssertEqual(decoded.maxTokens, 16384)
        XCTAssertEqual(decoded.temperature, 0.5)
        XCTAssertEqual(decoded, caps)
    }

    func testPerModelParametersMigrationFromLegacyData() throws {
        // Old data without maxTokens/temperature fields
        let legacyJSON = """
        {"supportsVision":true,"supportsToolUse":true,"supportsImageGeneration":false,"supportsReasoning":false}
        """
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: legacyJSON.data(using: .utf8)!)
        XCTAssertNil(decoded.maxTokens, "Legacy data without maxTokens should decode as nil")
        XCTAssertNil(decoded.temperature, "Legacy data without temperature should decode as nil")
    }

    @MainActor
    func testPerModelParametersPersistence() {
        let provider = LLMProvider(name: "Test")
        let caps = ModelCapabilities(maxTokens: 32000, temperature: 0.9)
        provider.setCapabilities(caps, for: "gpt-5.4")

        let retrieved = provider.capabilities(for: "gpt-5.4")
        XCTAssertEqual(retrieved.maxTokens, 32000)
        XCTAssertEqual(retrieved.temperature, 0.9)
    }

    @MainActor
    func testPerModelParametersNilFallsBackToProvider() {
        let provider = LLMProvider(name: "Test", maxTokens: 4096, temperature: 0.7)
        // Model with no parameter overrides
        let caps = ModelCapabilities(supportsVision: true)
        provider.setCapabilities(caps, for: "model-a")

        let retrieved = provider.capabilities(for: "model-a")
        XCTAssertNil(retrieved.maxTokens, "Per-model maxTokens should be nil (use provider default)")
        XCTAssertNil(retrieved.temperature, "Per-model temperature should be nil (use provider default)")
        // Provider defaults are applied only when resolving a request.
    }

    // MARK: - Inferred Capabilities

    func testInferredCapabilities_GPTFamily() {
        let cases: [(String, Bool)] = [
            ("gpt-5.4", true),
            ("openai/gpt-5.4", true),
            ("openai/gpt-5.4-nano", true),
            ("openai/gpt-5.3-codex", true),
            ("gpt-4o", true),
            ("gpt-4.1-mini", true),
            ("gpt-3.5-turbo", false),
        ]
        for (model, expectedVision) in cases {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertEqual(caps.supportsVision, expectedVision,
                           "\(model): expected vision=\(expectedVision)")
            XCTAssertTrue(caps.supportsToolUse,
                          "\(model): GPT models should support tool use")
            XCTAssertFalse(caps.supportsImageGeneration,
                           "\(model): GPT models should not generate images")
        }
    }

    func testInferredCapabilities_ClaudeFamily() {
        let visionModels = [
            "claude-sonnet-4-6",
            "claude-opus-4-6",
            "anthropic/claude-sonnet-4.6",
            "anthropic/claude-opus-4.6",
            "claude-3.5-sonnet",
            "claude-3-5-sonnet-20241022",
        ]
        for model in visionModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVision,
                          "\(model): expected vision=true")
            XCTAssertTrue(caps.supportsToolUse,
                          "\(model): expected toolUse=true")
            XCTAssertFalse(caps.supportsImageGeneration,
                           "\(model): expected imageGen=false")
        }

        let noVisionModels = [
            "claude-3-opus",
            "claude-3-haiku",
        ]
        for model in noVisionModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertFalse(caps.supportsVision,
                           "\(model): expected vision=false (below 3.5)")
        }
    }

    func testInferredCapabilities_GeminiVision() {
        let visionModels = [
            "gemini-3.1-pro-preview",
            "google/gemini-3.1-flash-lite-preview",
            "gemini-2.0-flash",
            "gemini-2.5-pro",
            "gemini-1.5-pro",
        ]
        for model in visionModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVision,
                          "\(model): expected vision=true")
            XCTAssertTrue(caps.supportsToolUse,
                          "\(model): expected toolUse=true")
            XCTAssertFalse(caps.supportsImageGeneration,
                           "\(model): expected imageGen=false")
        }

        let noVision = ModelCapabilities.inferred(from: "gemini-1.0-pro")
        XCTAssertFalse(noVision.supportsVision, "gemini-1.0 should not have vision")
    }

    func testInferredCapabilities_GeminiImageModels() {
        let imageModels = [
            "gemini-3.1-flash-image-preview",
            "gemini-3-pro-image-preview",
            "google/gemini-3.1-flash-image-preview",
        ]
        for model in imageModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVision,
                          "\(model): image models should support vision")
            XCTAssertTrue(caps.supportsImageGeneration,
                          "\(model): expected imageGen=true")
            XCTAssertFalse(caps.supportsToolUse,
                           "\(model): image models should NOT support tool use")
        }
    }

    func testInferredCapabilities_QwenFamily() {
        let visionModels = [
            "qwen3.6-plus",
            "qwen/qwen3.6-plus:free",
            "qwen2.5-vl-72b",
            "qwen-vl-max",
            "qwen-omni-turbo",
        ]
        for model in visionModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVision,
                          "\(model): expected vision=true")
            XCTAssertTrue(caps.supportsToolUse,
                          "\(model): expected toolUse=true")
        }

        let noVision = [
            "qwen2.5-72b",
            "qwen3-8b",
        ]
        for model in noVision {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertFalse(caps.supportsVision,
                           "\(model): expected vision=false (below 3.5, no vl/omni)")
        }
    }

    func testInferredCapabilities_UnknownModels() {
        // `deepseek-chat` is no longer "unknown" — it aliases DeepSeek v4
        // and gets handled in `testInferredCapabilities_DeepSeekFamily`.
        let unknowns = ["llama3", "mistral-large"]
        for model in unknowns {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertEqual(caps, .default,
                           "\(model): unknown model should return default capabilities")
        }
    }

    func testInferredCapabilities_DeepSeekFamily() {
        // DeepSeek v4 (any spelling) defaults to .high thinking — DeepSeek
        // ships with thinking enabled in its own server defaults.
        let v4Models = ["deepseek-chat", "deepseek-reasoner", "deepseek-v4-pro", "deepseek-v4-flash"]
        for model in v4Models {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertEqual(caps.thinkingLevel, .high, "\(model): expected thinking=high")
            XCTAssertTrue(caps.supportsReasoning, "\(model): expected supportsReasoning=true")
        }

        // v3 stays at default (no thinking).
        let v3 = ModelCapabilities.inferred(from: "deepseek-v3-chat")
        XCTAssertEqual(v3.thinkingLevel, .off, "v3 should not infer thinking")
    }

    func testInferredCapabilities_DedicatedVideoGenModels() {
        // Video gen models should infer supportsVideoGeneration = true
        // The API protocol is now determined by provider's apiStyle, not per-model
        let videoModels: [(String, String)] = [
            ("sora-2", "Sora"),
            ("veo-3", "Veo"),
            ("veo_2", "Veo underscore"),
            ("happyhorse-1.1-t2v", "HappyHorse T2V"),
            ("happyhorse-1.1-i2v", "HappyHorse I2V"),
            ("happyhorse-1.1-r2v", "HappyHorse R2V"),
            ("wan2.6-t2v", "Wan T2V"),
            ("wan2.7-i2v-flash", "Wan I2V"),
            ("wan2.6-vace", "Wan VACE"),
            ("runway-gen4", "Runway"),
            ("gen-3-alpha", "Gen-3"),
            ("gen-4-turbo", "Gen-4"),
            ("luma-photon", "Luma"),
            ("dream-machine-v1", "Dream Machine"),
            ("kling-v2", "Kling"),
            ("minimax-video-01", "MiniMax Video"),
            ("hailuo-01", "Hailuo"),
            ("doubao-seedance-2-0", "Seedance 2.0"),
            ("doubao-seedance-1-5-pro-251215", "Seedance 1.5 pro"),
            ("doubao-seedance-1-0-lite-t2v", "Seedance 1.0 lite t2v"),
        ]
        for (model, label) in videoModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVideoGeneration,
                          "\(label) (\(model)): expected videoGen=true")
            XCTAssertFalse(caps.supportsToolUse,
                           "\(label) (\(model)): video-only models should NOT support tool use")
        }
    }

    func testInferredCapabilities_DedicatedImageGenModels() {
        let imageModels: [(String, String)] = [
            ("dall-e-3", "DALL-E 3"),
            ("gpt-image-1", "GPT Image"),
            ("flux-pro-1.1", "Flux"),
            ("sd3-medium", "SD3"),
            ("sdxl-turbo", "SDXL"),
            ("stable-diffusion-xl", "Stable Diffusion"),
        ]
        for (model, label) in imageModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertEqual(caps.imageGenerationMode, .dedicatedAPI,
                           "\(label) (\(model)): expected imageGenMode=.dedicatedAPI")
            XCTAssertFalse(caps.supportsToolUse,
                           "\(label) (\(model)): image-only models should NOT support tool use")
            XCTAssertFalse(caps.supportsVideoGeneration,
                           "\(label) (\(model)): should not infer video generation")
        }
    }

    func testInferredCapabilities_DashScopeImageGenModels() {
        let imageModels: [(String, String)] = [
            ("wan2.7-image-pro", "Wan 2.7 Image Pro"),
            ("wan2.7-image", "Wan 2.7 Image"),
        ]
        for (model, label) in imageModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertEqual(caps.imageGenerationMode, .dashScope,
                           "\(label) (\(model)): expected imageGenMode=.dashScope")
            XCTAssertFalse(caps.supportsToolUse,
                           "\(label) (\(model)): image-only models should NOT support tool use")
            XCTAssertFalse(caps.supportsVideoGeneration,
                           "\(label) (\(model)): should not infer video generation")
        }
    }

    func testInferredCapabilities_VideoInputModels() {
        let videoInputModels = [
            "gemini-2.0-flash",
            "gemini-1.5-pro",
            "qwen2.5-vl-72b",
            "qwen-omni-turbo",
            "internvl-chat-v2",
            "pixtral-12b",
        ]
        for model in videoInputModels {
            let caps = ModelCapabilities.inferred(from: model)
            XCTAssertTrue(caps.supportsVideoInput,
                          "\(model): expected supportsVideoInput=true")
            XCTAssertTrue(caps.supportsVision,
                          "\(model): video input models should also support vision")
            XCTAssertFalse(caps.supportsVideoGeneration,
                           "\(model): video INPUT models should not infer video GENERATION")
        }
    }

    func testInferredCapabilities_DoesNotOverrideExisting() {
        let custom = ModelCapabilities(
            supportsVision: false,
            supportsToolUse: false,
            supportsImageGeneration: true,
            supportsReasoning: true
        )
        let inferred = ModelCapabilities.inferred(from: "gpt-5.4")
        XCTAssertNotEqual(inferred, custom,
                          "Inferred and custom should differ — caller decides which to use")
    }

    // MARK: - APIStyle (video protocol cases)

    func testAPIStyleVideoProtocolCases() {
        // Verify video protocol cases exist in APIStyle
        XCTAssertTrue(APIStyle.allCases.contains(.googleVeo))
        XCTAssertTrue(APIStyle.allCases.contains(.dashScope))
        XCTAssertTrue(APIStyle.allCases.contains(.kling))
        XCTAssertTrue(APIStyle.allCases.contains(.seedance))
    }

    func testAPIStyleCaseSubsets() {
        XCTAssertEqual(APIStyle.llmCases, [.openAI, .openAIResponses, .anthropic])
        XCTAssertEqual(APIStyle.imageCases, [.openAI, .dashScope])
        XCTAssertTrue(APIStyle.videoCases.contains(.openAI))
        XCTAssertTrue(APIStyle.videoCases.contains(.googleVeo))
        XCTAssertTrue(APIStyle.videoCases.contains(.kling))
    }

    // MARK: - ModelCapabilities with supportsVideoGeneration

    func testCapabilitiesVideoGenBoolCodableRoundTrip() throws {
        let caps = ModelCapabilities(supportsVideoGeneration: true)
        let data = try JSONEncoder().encode(caps)
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: data)
        XCTAssertTrue(decoded.supportsVideoGeneration)
        XCTAssertEqual(decoded, caps)
    }

    func testCapabilitiesVideoGenDefaultIsFalse() {
        let caps = ModelCapabilities()
        XCTAssertFalse(caps.supportsVideoGeneration)
    }

    func testCapabilitiesLegacyVideoGenModeMigration() throws {
        // Old data with videoGenerationMode enum should migrate to supportsVideoGeneration bool
        let json = """
        {"supportsVision":false,"supportsToolUse":false,"videoGenerationMode":"seedance"}
        """
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: json.data(using: .utf8)!)
        XCTAssertTrue(decoded.supportsVideoGeneration,
                      "Legacy videoGenerationMode != none should migrate to supportsVideoGeneration=true")
    }

    func testCapabilitiesLegacyJSONWithoutVideoGenMode() throws {
        let json = """
        {"supportsVision":true,"supportsToolUse":true,"supportsImageGeneration":false,"supportsReasoning":false}
        """
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: json.data(using: .utf8)!)
        XCTAssertFalse(decoded.supportsVideoGeneration,
                       "Legacy data without video fields should default to false")
    }

    // MARK: - ProviderType

    func testProviderTypeCodableRoundTrip() throws {
        for type in ProviderType.allCases {
            let data = try JSONEncoder().encode(type)
            let decoded = try JSONDecoder().decode(ProviderType.self, from: data)
            XCTAssertEqual(decoded, type,
                           "ProviderType.\(type.rawValue) should survive encode/decode")
        }
    }

    @MainActor
    func testProviderTypeDefaultIsLLM() {
        let provider = LLMProvider(name: "Test")
        XCTAssertEqual(provider.providerType, .llm)
        XCTAssertFalse(provider.isVideoOnly)
        XCTAssertFalse(provider.isImageOnly)
        XCTAssertFalse(provider.isMediaOnly)
    }

    @MainActor
    func testProviderTypeVideoOnly() {
        let provider = LLMProvider(name: "Test")
        provider.providerType = .videoOnly
        XCTAssertTrue(provider.isVideoOnly)
        XCTAssertFalse(provider.isImageOnly)
        XCTAssertTrue(provider.isMediaOnly)
    }

    @MainActor
    func testProviderTypeImageOnly() {
        let provider = LLMProvider(name: "Test")
        provider.providerType = .imageOnly
        XCTAssertFalse(provider.isVideoOnly)
        XCTAssertTrue(provider.isImageOnly)
        XCTAssertTrue(provider.isMediaOnly)
    }

    // MARK: - Enabled Models

    @MainActor
    func testEnabledModelsDefault() {
        let provider = LLMProvider(name: "Test", modelName: "gpt-4o")
        XCTAssertTrue(provider.enabledModels.contains("gpt-4o"))
    }

    @MainActor
    func testEnabledModelsWithAdditional() {
        let provider = LLMProvider(name: "Test", modelName: "gpt-4o")
        provider.enabledModels = ["gpt-4o", "gpt-3.5-turbo"]

        let models = provider.enabledModels
        XCTAssertTrue(models.contains("gpt-4o"))
        XCTAssertTrue(models.contains("gpt-3.5-turbo"))
    }

    @MainActor
    func testEnabledModelsAlwaysIncludesDefault() {
        let provider = LLMProvider(name: "Test", modelName: "gpt-4o")
        provider.enabledModels = ["gpt-3.5-turbo"]

        let models = provider.enabledModels
        XCTAssertTrue(models.contains("gpt-4o"), "Default model should always be included")
    }

    // MARK: - Cached Model List

    @MainActor
    func testCachedModelListEmpty() {
        let provider = LLMProvider(name: "Test")
        XCTAssertTrue(provider.cachedModelList.isEmpty)
    }

    @MainActor
    func testCachedModelListRoundTrip() {
        let provider = LLMProvider(name: "Test")
        provider.cachedModelList = ["model-a", "model-b", "model-c"]
        XCTAssertEqual(provider.cachedModelList, ["model-a", "model-b", "model-c"])
    }

    @MainActor
    func testCachedModelListClear() {
        let provider = LLMProvider(name: "Test")
        provider.cachedModelList = ["model-a"]
        provider.cachedModelList = []
        XCTAssertTrue(provider.cachedModelList.isEmpty)
        XCTAssertNil(provider.cachedModelListRaw)
    }

    // MARK: - SwiftData Persistence

    @MainActor
    func testProviderPersistence() throws {
        let provider = LLMProvider(
            name: "Persistent Provider",
            endpoint: "https://example.com/v1",
            apiKey: "test-key",
            modelName: "test-model"
        )
        provider.apiStyle = .anthropic
        provider.setCapabilities(
            ModelCapabilities(supportsVision: true, supportsReasoning: true),
            for: "test-model"
        )

        context.insert(provider)
        try context.save()

        let fetchDescriptor = FetchDescriptor<LLMProvider>(
            predicate: #Predicate { $0.name == "Persistent Provider" }
        )
        let fetched = try context.fetch(fetchDescriptor)
        XCTAssertEqual(fetched.count, 1)

        let retrieved = fetched.first!
        XCTAssertEqual(retrieved.name, "Persistent Provider")
        XCTAssertEqual(retrieved.endpoint, "https://example.com/v1")
        XCTAssertEqual(retrieved.apiStyle, .anthropic)
        XCTAssertTrue(retrieved.capabilities(for: "test-model").supportsVision)
        XCTAssertTrue(retrieved.capabilities(for: "test-model").supportsReasoning)
    }

    // MARK: - ToolCallResult

    func testToolCallResultInit() {
        let result = ToolCallResult("Success")
        XCTAssertEqual(result.text, "Success")
        XCTAssertNil(result.imageAttachments)
    }

    func testToolCallResultCancelled() {
        let result = ToolCallResult.cancelled
        XCTAssertTrue(result.text.contains("Cancelled"))
    }
}
