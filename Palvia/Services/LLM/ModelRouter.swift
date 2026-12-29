import Foundation
import SwiftData

/// Resolves LLM providers for agents and handles automatic failover.
final class ModelRouter {
    private let modelContext: ModelContext
    private let urlSession: URLSession
    private(set) var lastUsedProviderName: String?
    private(set) var failoverOccurred = false

    init(modelContext: ModelContext, urlSession: URLSession = .shared) {
        self.modelContext = modelContext
        self.urlSession = urlSession
    }

    // MARK: - Provider resolution

    /// Returns the ordered list of providers for an agent: primary first, then fallbacks.
    /// Media-only providers (image/video) are excluded since they cannot handle chat completions.
    func resolveProviderChain(for agent: Agent) -> [LLMProvider] {
        var chain: [LLMProvider] = []

        if let primaryId = agent.primaryProviderId, let p = fetchProvider(id: primaryId), !p.isMediaOnly {
            chain.append(p)
        }

        for fbId in agent.fallbackProviderIds {
            if let p = fetchProvider(id: fbId), !p.isMediaOnly, !chain.contains(where: { $0.id == p.id }) {
                chain.append(p)
            }
        }

        if chain.isEmpty {
            if let global = fetchGlobalDefault(), !global.isMediaOnly {
                chain.append(global)
            }
        }

        return chain
    }

    /// Returns the primary provider for an agent (first in chain).
    func primaryProvider(for agent: Agent) -> LLMProvider? {
        resolveProviderChain(for: agent).first
    }

    /// Resolve the model capabilities for the primary (first) provider+model pair.
    func primaryModelCapabilities(for agent: Agent) -> ModelCapabilities {
        let chain = resolveProviderChainWithModels(for: agent)
        guard let first = chain.first else { return .default }
        let effectiveModel = first.modelName ?? first.provider.modelName
        return first.provider.capabilities(for: effectiveModel)
    }

    /// Returns the provider for sub-agent creation.
    func subAgentProvider(for agent: Agent) -> LLMProvider? {
        if let subId = agent.subAgentProviderId, let p = fetchProvider(id: subId) {
            return p
        }
        return primaryProvider(for: agent)
    }

    /// Returns a provider by specific ID, or nil.
    func providerById(_ id: UUID) -> LLMProvider? {
        fetchProvider(id: id)
    }

    /// Returns the resolved chain with model name overrides,
    /// filtered by the agent's model whitelist if configured.
    /// Same provider can appear multiple times with different models.
    func resolveProviderChainWithModels(for agent: Agent) -> [(provider: LLMProvider, modelName: String?)] {
        var chain: [(provider: LLMProvider, modelName: String?)] = []
        var seen = Set<String>()

        func effectiveModel(provider: LLMProvider, override: String?) -> String {
            override ?? provider.modelName
        }

        func dedupKey(provider: LLMProvider, override: String?) -> String {
            "\(provider.id.uuidString):\(effectiveModel(provider: provider, override: override))"
        }

        if let primaryId = agent.primaryProviderId, let p = fetchProvider(id: primaryId) {
            let key = dedupKey(provider: p, override: agent.primaryModelNameOverride)
            chain.append((p, agent.primaryModelNameOverride))
            seen.insert(key)
        }

        let fbNames = agent.fallbackModelNames
        for (i, fbId) in agent.fallbackProviderIds.enumerated() {
            if let p = fetchProvider(id: fbId) {
                let modelOverride = i < fbNames.count && !fbNames[i].isEmpty ? fbNames[i] : nil
                let key = dedupKey(provider: p, override: modelOverride)
                if !seen.contains(key) {
                    chain.append((p, modelOverride))
                    seen.insert(key)
                }
            }
        }

        if chain.isEmpty {
            if let global = fetchGlobalDefault() {
                chain.append((global, nil))
            }
        }

        return applyModelWhitelist(chain, for: agent)
    }

    /// Filters a resolved provider chain through the agent's model whitelist.
    /// If the whitelist is empty, all models pass through unchanged.
    private func applyModelWhitelist(
        _ chain: [(provider: LLMProvider, modelName: String?)],
        for agent: Agent
    ) -> [(provider: LLMProvider, modelName: String?)] {
        let whitelist = agent.allowedModelIds
        guard !whitelist.isEmpty else { return chain }

        return chain.filter { entry in
            let effectiveModel = entry.modelName ?? entry.provider.modelName
            return whitelist.contains("\(entry.provider.id.uuidString):\(effectiveModel)")
        }
    }

    // MARK: - Streaming with failover

    // The async entry points below are isolated to the main actor: in the
    // Swift 5 language mode a nonisolated async function hops to the global
    // concurrent executor, which would run `modelContext.fetch` (via
    // `resolveProviderChainWithModels`) on a background thread while the
    // main thread concurrently uses the same ModelContext — a data race
    // that crashes inside SwiftData's snapshot update during fetch.

    /// Resolve both tool use and vision for this attempt, preserving the
    /// agent's permissions and skill tools. Return the same list for accounting.
    @MainActor
    private func tools(for agent: Agent, settings: ModelRequestSettings) -> [LLMToolDefinition] {
        guard settings.capabilities.supportsToolUse else { return [] }
        return ToolDefinitions.tools(for: agent, supportsVision: settings.capabilities.supportsVision)
    }

    /// Build the history for each attempted model. A fallback can have a
    /// different budget and may need messages omitted for the primary.
    @MainActor
    func chatCompletionStreamWithFailover(
        agent: Agent,
        messages buildMessages: (ModelRequestSettings) -> [LLMChatMessage]
    ) async throws -> (stream: AsyncStream<StreamChunk>, providerName: String, settings: ModelRequestSettings,
                       tools: [LLMToolDefinition], cancel: @Sendable () -> Void) {
        let chain = resolveProviderChainWithModels(for: agent)
        guard !chain.isEmpty else { throw emptyChainError(for: agent) }

        failoverOccurred = false
        let overrides = agent.requestOverrides

        for (index, entry) in chain.enumerated() {
            do {
                try Task.checkCancellation()
                let service = LLMService(provider: entry.provider, modelNameOverride: entry.modelName,
                                         overrides: overrides, urlSession: urlSession)
                let settings = service.requestSettings
                let toolDefs = tools(for: agent, settings: settings)
                let providerName = "\(entry.provider.name) (\(settings.model))"
                let (stream, cancel) = try await service.chatCompletionStream(
                    messages: buildMessages(settings),
                    tools: toolDefs.isEmpty ? nil : toolDefs,
                    settings: settings
                )
                lastUsedProviderName = providerName
                failoverOccurred = index > 0
                return (stream, providerName, settings, toolDefs, cancel)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                let isLast = index == chain.count - 1
                if isLast { throw error }
            }
        }

        throw ChatError.noProviderConfigured
    }

    // MARK: - Non-streaming with failover

    @MainActor
    func chatCompletionWithFailover(
        agent: Agent,
        messages buildMessages: (ModelRequestSettings) -> [LLMChatMessage]
    ) async throws -> (response: LLMChatResponse, providerName: String, tools: [LLMToolDefinition]) {
        let chain = resolveProviderChainWithModels(for: agent)
        guard !chain.isEmpty else { throw emptyChainError(for: agent) }

        failoverOccurred = false
        let overrides = agent.requestOverrides

        for (index, entry) in chain.enumerated() {
            do {
                try Task.checkCancellation()
                let service = LLMService(provider: entry.provider, modelNameOverride: entry.modelName,
                                         overrides: overrides, urlSession: urlSession)
                let settings = service.requestSettings
                let toolDefs = tools(for: agent, settings: settings)
                let providerName = "\(entry.provider.name) (\(settings.model))"
                let response = try await service.chatCompletion(
                    messages: buildMessages(settings),
                    tools: toolDefs.isEmpty ? nil : toolDefs,
                    settings: settings
                )
                lastUsedProviderName = providerName
                failoverOccurred = index > 0
                return (response, providerName, toolDefs)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                let isLast = index == chain.count - 1
                if isLast { throw error }
            }
        }

        throw ChatError.noProviderConfigured
    }

    // MARK: - Specific provider (no failover)

    @MainActor
    func chatCompletionStreamWith(
        provider: LLMProvider,
        messages: [LLMChatMessage],
        tools: [LLMToolDefinition]?
    ) async throws -> (stream: AsyncStream<StreamChunk>, cancel: @Sendable () -> Void) {
        let service = LLMService(provider: provider, urlSession: urlSession)
        return try await service.chatCompletionStream(messages: messages, tools: tools)
    }

    @MainActor
    func chatCompletionWith(
        provider: LLMProvider,
        messages: [LLMChatMessage],
        tools: [LLMToolDefinition]?
    ) async throws -> LLMChatResponse {
        let service = LLMService(provider: provider, urlSession: urlSession)
        return try await service.chatCompletion(messages: messages, tools: tools)
    }

    // MARK: - Provider queries

    func fetchAllProviders() -> [LLMProvider] {
        assertMainThread()
        let descriptor = FetchDescriptor<LLMProvider>(sortBy: [SortDescriptor(\.name)])
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    // MARK: - Private

    /// Debug guard for every `modelContext.fetch` in this class: the context
    /// is the main-thread ModelContext, so any fetch off the main thread is a
    /// data race with concurrent main-thread SwiftData use. Tripping here in
    /// a debug build or unit test catches the race deterministically instead
    /// of crashing intermittently in production.
    private func assertMainThread() {
        assert(Thread.isMainThread, "ModelRouter must access its ModelContext on the main thread")
    }

    private func fetchProvider(id: UUID) -> LLMProvider? {
        assertMainThread()
        let descriptor = FetchDescriptor<LLMProvider>(
            predicate: #Predicate { $0.id == id }
        )
        return try? modelContext.fetch(descriptor).first
    }

    private func fetchGlobalDefault() -> LLMProvider? {
        assertMainThread()
        var descriptor = FetchDescriptor<LLMProvider>(
            predicate: #Predicate { $0.isDefault == true }
        )
        descriptor.fetchLimit = 1
        if let p = try? modelContext.fetch(descriptor).first { return p }
        let all = FetchDescriptor<LLMProvider>(sortBy: [SortDescriptor(\.createdAt)])
        return try? modelContext.fetch(all).first
    }

    /// Distinguishes between "no providers at all" and "whitelist filtered out everything".
    private func emptyChainError(for agent: Agent) -> Error {
        if !agent.allowedModelIds.isEmpty {
            return ChatError.whitelistBlockedAllModels
        }
        return ChatError.noProviderConfigured
    }
}
