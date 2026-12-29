import Foundation

/// Anthropic API adapter.
///
/// Handles the Anthropic-specific message format, extended thinking,
/// and streaming protocol differences.
final class AnthropicAdapter: LLMAPIAdapter, @unchecked Sendable {
    let context: LLMAdapterContext
    /// Accumulator for streaming tool calls. Reset per stream session.
    private var toolAccum = ToolCallAccumulator()
    /// Tracks block types during streaming for thinking vs text disambiguation.
    private var activeBlockTypes: [Int: String] = [:]
    /// Accumulates raw Anthropic usage across `message_start` and `message_delta`
    /// so total input (`input + cache_creation + cache_read`) is computed over
    /// the complete usage payload rather than overwritten by partial deltas.
    private var streamUsage: AnthropicUsage?

    init(context: LLMAdapterContext) {
        self.context = context
    }

    // MARK: - Requests

    func buildRequest(
        settings: ModelRequestSettings,
        messages: [LLMChatMessage],
        tools: [LLMToolDefinition]?,
        stream: Bool
    ) throws -> URLRequest {
        if stream {
            toolAccum = ToolCallAccumulator()
            activeBlockTypes = [:]
            streamUsage = nil
        }
        let body = buildAnthropicBody(settings: settings, messages: messages, tools: tools, stream: stream)
        return try buildAnthropicURLRequest(body: body)
    }

    func parseChatResponse(data: Data) throws -> LLMChatResponse {
        let anthropicResp = try JSONDecoder().decode(AnthropicResponse.self, from: data)
        return convertAnthropicResponse(anthropicResp)
    }

    // MARK: - Streaming

    func processStreamEvent(_ event: SSEEvent) -> [StreamChunk] {
        switch event {
        case .message(let data):
            return processAnthropicMessage(data)
        case .done:
            var chunks: [StreamChunk] = []
            for toolCall in toolAccum.flush() {
                chunks.append(.toolCall(toolCall))
            }
            chunks.append(.done)
            return chunks
        }
    }

    // MARK: - Models

    func buildModelsRequest() throws -> URLRequest {
        try APIRequestBuilder.jsonGET(
            base: context.baseURL,
            path: "/models",
            apiKey: context.apiKey,
            style: .anthropic
        )
    }

    func parseModelsResponse(data: Data) throws -> [String] {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = json["data"] as? [[String: Any]] {
            return models.compactMap { $0["id"] as? String }.sorted()
        }
        return []
    }

    // MARK: - Stream Event Processing

    private func processAnthropicMessage(_ data: String) -> [StreamChunk] {
        guard let jsonData = data.data(using: .utf8),
              let streamEvent = try? JSONDecoder().decode(AnthropicStreamEvent.self, from: jsonData)
        else { return [] }

        var chunks: [StreamChunk] = []

        switch streamEvent.type {
        case "message_start":
            if let msgUsage = streamEvent.message?.usage, msgUsage.hasAnyValue {
                let merged = streamUsage?.merging(msgUsage) ?? msgUsage
                streamUsage = merged
                chunks.append(.usage(merged.asLLMUsage))
            }

        case "content_block_start":
            if let idx = streamEvent.index, let block = streamEvent.contentBlock {
                activeBlockTypes[idx] = block.type
                if block.type == "tool_use" {
                    toolAccum.accumulate(
                        index: idx,
                        id: block.id ?? "call_\(UUID().uuidString.prefix(8))",
                        name: block.name,
                        arguments: nil
                    )
                }
            }

        case "content_block_delta":
            if let idx = streamEvent.index, let delta = streamEvent.delta {
                let blockType = activeBlockTypes[idx] ?? delta.type
                switch delta.type {
                case "text_delta":
                    if blockType == "thinking" {
                        if let text = delta.text { chunks.append(.thinking(text)) }
                    } else {
                        if let text = delta.text { chunks.append(.content(text)) }
                    }
                case "thinking_delta":
                    if let text = delta.thinking { chunks.append(.thinking(text)) }
                case "signature_delta":
                    if let sig = delta.signature, !sig.isEmpty {
                        chunks.append(.thinkingSignature(sig))
                    }
                case "input_json_delta":
                    if let json = delta.partialJson {
                        toolAccum.accumulate(index: idx, id: nil, name: nil, arguments: json)
                    }
                default:
                    break
                }
            }

        case "content_block_stop":
            break

        case "message_delta":
            if let usage = streamEvent.usage, usage.hasAnyValue {
                let merged = streamUsage?.merging(usage) ?? usage
                streamUsage = merged
                chunks.append(.usage(merged.asLLMUsage))
            }
            if let stopReason = streamEvent.delta?.stopReason {
                if (stopReason == "tool_use" || stopReason == "tool_calls"),
                   toolAccum.hasPending {
                    for toolCall in toolAccum.flush() {
                        chunks.append(.toolCall(toolCall))
                    }
                }
                chunks.append(.finishReason(StreamFinishReason(rawValue: stopReason)))
            }

        case "message_stop":
            for toolCall in toolAccum.flush() {
                chunks.append(.toolCall(toolCall))
            }
            chunks.append(.done)

        case "error":
            chunks.append(.error(data))

        default:
            break
        }

        return chunks
    }

    // MARK: - Anthropic Body Building

    private func buildAnthropicBody(
        settings: ModelRequestSettings,
        messages: [LLMChatMessage],
        tools: [LLMToolDefinition]?,
        stream: Bool
    ) -> AnthropicRequest {
        var systemBlocks: [AnthropicSystemBlock] = []
        var anthropicMessages: [AnthropicMessage] = []

        for msg in messages {
            switch msg.role {
            case .system:
                if let content = msg.content, !content.isEmpty {
                    systemBlocks.append(AnthropicSystemBlock(type: "text", text: content))
                }
            case .user:
                var blocks: [AnthropicContentBlock] = []
                if let parts = msg.contentParts, !parts.isEmpty {
                    for part in parts {
                        switch part {
                        case .text(let text):
                            if !text.isEmpty { blocks.append(.text(text)) }
                        case .imageURL(let url, _):
                            if let parsed = parseBase64DataURI(url) {
                                blocks.append(.image(mediaType: parsed.mediaType, data: parsed.data))
                            }
                        case .videoURL:
                            break
                        }
                    }
                } else if let content = msg.content, !content.isEmpty {
                    blocks.append(.text(content))
                }
                if !blocks.isEmpty {
                    anthropicMessages.append(AnthropicMessage(role: "user", content: blocks))
                }
            case .assistant:
                var blocks: [AnthropicContentBlock] = []
                // Echo any prior thinking trace back. Sending it broadly is
                // harmless (Anthropic & DeepSeek both tolerate it on non-tool
                // turns) and matches the OpenAI-compat path's behavior for
                // `reasoning_content` (cb1ec24). Per spec the thinking block
                // must precede text/tool_use.
                if let reasoning = msg.reasoningContent, !reasoning.isEmpty {
                    blocks.append(.thinking(text: reasoning, signature: msg.thinkingSignature))
                }
                if let content = msg.content, !content.isEmpty {
                    blocks.append(.text(content))
                }
                if let toolCalls = msg.toolCalls {
                    for tc in toolCalls {
                        blocks.append(.toolUse(id: tc.id, name: tc.function.name, input: tc.function.arguments))
                    }
                }
                if !blocks.isEmpty {
                    anthropicMessages.append(AnthropicMessage(role: "assistant", content: blocks))
                }
            case .tool:
                let toolUseId = msg.toolCallId ?? ""
                let block: AnthropicContentBlock

                if let parts = msg.contentParts,
                   parts.contains(where: { if case .imageURL = $0 { return true }; return false }) {
                    var blocks: [AnthropicToolResultBlock] = []
                    for part in parts {
                        switch part {
                        case .text(let text):
                            if !text.isEmpty { blocks.append(.text(text)) }
                        case .imageURL(let url, _):
                            if let parsed = parseBase64DataURI(url) {
                                blocks.append(.image(mediaType: parsed.mediaType, data: parsed.data))
                            }
                        case .videoURL:
                            break
                        }
                    }
                    block = .toolResultRich(toolUseId: toolUseId, blocks: blocks)
                } else {
                    let content = msg.content ?? ""
                    block = .toolResult(toolUseId: toolUseId, content: content)
                }

                let isToolResultBlock: (AnthropicContentBlock) -> Bool = {
                    switch $0 {
                    case .toolResult, .toolResultRich: return true
                    default: return false
                    }
                }
                if let last = anthropicMessages.last, last.role == "user",
                   last.content.allSatisfy(isToolResultBlock) {
                    var merged = last.content
                    merged.append(block)
                    anthropicMessages[anthropicMessages.count - 1] = AnthropicMessage(role: "user", content: merged)
                } else {
                    anthropicMessages.append(AnthropicMessage(role: "user", content: [block]))
                }
            }
        }

        anthropicMessages = mergeConsecutiveRoles(anthropicMessages)

        var anthropicTools: [AnthropicTool]? = nil
        if let tools = tools, !tools.isEmpty {
            anthropicTools = tools.map {
                AnthropicTool(name: $0.function.name, description: $0.function.description, inputSchema: $0.function.parameters)
            }
        }

        // -- Apply prompt-caching breakpoints --
        // Breakpoint 1: last system block (caches the full system prompt)
        if !systemBlocks.isEmpty {
            systemBlocks[systemBlocks.count - 1].cacheControl = .ephemeral
        }

        // Breakpoint 2: last tool definition (caches system + tools)
        if var tools = anthropicTools, !tools.isEmpty {
            tools[tools.count - 1].cacheControl = .ephemeral
            anthropicTools = tools
        }

        // Breakpoint 3: penultimate user turn (caches conversation prefix)
        // Find the second-to-last user message so that only the final
        // user turn is uncached — maximising cache hits across turns.
        let userIndices = anthropicMessages.indices.filter { anthropicMessages[$0].role == "user" }
        if userIndices.count >= 2 {
            let penultimateIdx = userIndices[userIndices.count - 2]
            anthropicMessages[penultimateIdx].cacheControlOnLast = .ephemeral
        }

        return AnthropicRequest(
            model: settings.model,
            maxTokens: settings.outputLimit,
            system: systemBlocks.isEmpty ? nil : systemBlocks,
            messages: anthropicMessages,
            tools: anthropicTools,
            stream: stream,
            temperature: settings.temperature,
            thinking: settings.anthropicThinking,
            outputConfig: settings.effort.map(AnthropicOutputConfig.init(effort:))
        )
    }

    // MARK: - Helpers

    private func mergeConsecutiveRoles(_ messages: [AnthropicMessage]) -> [AnthropicMessage] {
        var result: [AnthropicMessage] = []
        for msg in messages {
            if let last = result.last, last.role == msg.role {
                var merged = last.content
                merged.append(contentsOf: msg.content)
                result[result.count - 1] = AnthropicMessage(role: msg.role, content: merged)
            } else {
                result.append(msg)
            }
        }
        return result
    }

    private func convertAnthropicResponse(_ resp: AnthropicResponse) -> LLMChatResponse {
        var content = ""
        var toolCalls: [LLMToolCall] = []
        var thinkingText = ""
        var thinkingSignature: String?

        for block in resp.content {
            switch block.type {
            case "text":
                content += block.text ?? ""
            case "thinking":
                thinkingText += block.thinking ?? ""
                if let sig = block.signature, !sig.isEmpty {
                    thinkingSignature = sig
                }
            case "tool_use":
                let args = block.input?.jsonString ?? "{}"
                toolCalls.append(LLMToolCall(
                    id: block.id ?? "call_\(UUID().uuidString.prefix(8))",
                    name: block.name ?? "",
                    arguments: args
                ))
            default:
                break
            }
        }

        let message = LLMChatMessage(
            role: .assistant,
            content: content.isEmpty ? nil : content,
            toolCalls: toolCalls.isEmpty ? nil : toolCalls,
            reasoningContent: thinkingText.isEmpty ? nil : thinkingText,
            thinkingSignature: thinkingSignature
        )
        let choice = LLMChoice(index: 0, message: message, delta: nil, finishReason: resp.stopReason)
        let usage = resp.usage.flatMap { $0.hasAnyValue ? $0.asLLMUsage : nil }
        return LLMChatResponse(id: resp.id, choices: [choice], usage: usage)
    }

    private func parseBase64DataURI(_ uri: String) -> (mediaType: String, data: String)? {
        guard uri.hasPrefix("data:") else { return nil }
        let withoutPrefix = String(uri.dropFirst(5))
        guard let semicolonIdx = withoutPrefix.firstIndex(of: ";") else { return nil }
        let mediaType = String(withoutPrefix[withoutPrefix.startIndex..<semicolonIdx])
        let afterSemicolon = String(withoutPrefix[withoutPrefix.index(after: semicolonIdx)...])
        guard afterSemicolon.hasPrefix("base64,") else { return nil }
        let data = String(afterSemicolon.dropFirst(7))
        return (mediaType, data)
    }

    private func buildAnthropicURLRequest<T: Encodable>(body: T) throws -> URLRequest {
        let bodyData = try APIRequestBuilder.stableJSONEncoder.encode(body)
        return try APIRequestBuilder.jsonPOST(
            base: context.baseURL,
            path: "/messages",
            apiKey: context.apiKey,
            style: .anthropic,
            body: bodyData
        )
    }
}
