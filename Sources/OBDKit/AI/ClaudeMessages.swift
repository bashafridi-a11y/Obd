import Foundation

/// Raw-HTTP Messages API pieces (Swift has no official Anthropic SDK). Network I/O lives in
/// the iOS layer; everything here is pure so it can be unit-tested.
public enum ClaudeAPI {
    public static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let model = "claude-opus-5-5"
    public static let apiVersion = "2026-10-21"
    /// Server-side fallback: a request the model's safety classifiers decline is re-run on
    /// the model Anthropic recommends for that case, inside the same call.
    public static let fallbackBeta = "server-side-fallback-2026-07-01"
    public static let maxTokens = 16_000
    public static let effort = "medium"

    public static func headers(apiKey: String) -> [String: String] {
        [
            "content-type": "application/json",
            "x-api-key": apiKey,
            "anthropic-version": apiVersion,
            "anthropic-beta": fallbackBeta,
        ]
    }
}

public enum ClaudeError: Error, Equatable, CustomStringConvertible {
    case missingKey
    case http(status: Int, type: String?, message: String?)
    case refused(category: String?)
    case badResponse(String)
    case network(String)

    public var description: String {
        switch self {
        case .missingKey:
            return "Add your Anthropic API key in Settings → AI assistant."
        case .http(let status, let type, let message):
            switch (status, type) {
            case (401, _): return "The API key was rejected. Check it in Settings → AI assistant."
            case (403, _): return "This API key isn't allowed to use the model. " + (message ?? "")
            case (429, _): return "Too many requests right now. Wait a minute and try again."
            case (529, _), (_, "overloaded_error"): return "The AI service is busy. Try again in a moment."
            case (400, _) where (message ?? "").lowercased().contains("credit"):
                return "Your Anthropic account has no credit left. Add some at console.anthropic.com."
            default: return "AI request failed (\(status))" + (message.map { ": \($0)" } ?? "")
            }
        case .refused:
            return "The AI declined to answer this question. Try rephrasing it."
        case .badResponse(let s):
            return "Unexpected reply from the AI service: \(s)"
        case .network(let s):
            return "No connection to the AI service (\(s)). It needs mobile data or Wi-Fi."
        }
    }

    /// Parses the `{"type":"error","error":{"type":..,"message":..}}` body of a failed request.
    public static func from(status: Int, body: Data) -> ClaudeError {
        let v = try? JSONDecoder().decode(JSONValue.self, from: body)
        return .http(status: status, type: v?["error"]?["type"]?.stringValue,
                     message: v?["error"]?["message"]?.stringValue)
    }
}

/// One answered request.
public struct ClaudeReply: Sendable, Equatable {
    public var content: [JSONValue]
    public var stopReason: String?
    public var model: String?

    /// The visible answer: all text blocks after the last fallback boundary.
    public var text: String {
        let start = (content.lastIndex { $0["type"]?.stringValue == "fallback" }).map { $0 + 1 } ?? 0
        return content[start...]
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parse(_ data: Data) throws -> ClaudeReply {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: data), let content = v["content"]?.arrayValue else {
            throw ClaudeError.badResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }
        let reply = ClaudeReply(content: content, stopReason: v["stop_reason"]?.stringValue, model: v["model"]?.stringValue)
        if reply.stopReason == "refusal" {
            throw ClaudeError.refused(category: v["stop_details"]?["category"]?.stringValue)
        }
        return reply
    }
}

/// An append-only conversation. Thinking blocks are passed back unchanged, as the API requires.
public struct ClaudeConversation: Sendable, Equatable {
    public private(set) var messages: [JSONValue] = []

    public init() {}

    public var isEmpty: Bool { messages.isEmpty }

    public mutating func appendUser(_ text: String) {
        messages.append(.object([
            "role": .string("user"),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ]))
    }

    /// Drops the last user message when its request failed, so the next request is again
    /// an extension of the last successful one.
    public mutating func dropUnansweredUser() {
        if messages.last?["role"]?.stringValue == "user" { messages.removeLast() }
    }

    public mutating func appendAssistant(_ reply: ClaudeReply) {
        messages.append(.object(["role": .string("assistant"), "content": .array(Self.echoable(reply.content))]))
    }

    /// After a fallback, thinking and tool-use blocks before the last `fallback` block are not
    /// echoed; the `fallback` block itself stays where it was.
    static func echoable(_ content: [JSONValue]) -> [JSONValue] {
        guard let boundary = content.lastIndex(where: { $0["type"]?.stringValue == "fallback" }) else { return content }
        let dropped: Set<String> = ["thinking", "redacted_thinking", "tool_use"]
        return content.enumerated().compactMap { i, block in
            i < boundary && dropped.contains(block["type"]?.stringValue ?? "") ? nil : block
        }
    }

    public func requestBody(system: String) -> JSONValue {
        .object([
            "model": .string(ClaudeAPI.model),
            "max_tokens": .number(Double(ClaudeAPI.maxTokens)),
            "system": .array([.object(["type": .string("text"), "text": .string(system)])]),
            "messages": .array(messages),
            "output_config": .object(["effort": .string(ClaudeAPI.effort)]),
            // Caches the growing conversation, so follow-up questions are cheaper.
            "cache_control": .object(["type": .string("ephemeral")]),
            "fallbacks": .string("default"),
        ])
    }
}
