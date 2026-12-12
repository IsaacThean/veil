import Foundation

/// One chat message in the UI.
struct ChatMessage: Identifiable {
    let id = UUID()
    enum Role { case user, assistant, system, tool }
    var role: Role
    var content: String
    var reasoning: String = ""
    var isError: Bool = false
    var hasImage: Bool = false
    /// Assistant messages that requested tool calls (for display + API rebuild).
    var toolCalls: [ToolCall] = []
    /// Tool-result messages reference the call they answer.
    var toolCallId: String = ""
    var toolName: String = ""
}

/// A tool invocation requested by the model.
struct ToolCall: Identifiable {
    var id: String
    var name: String
    var argumentsJSON: String
}

/// A single event emitted while streaming a completion.
enum StreamEvent {
    case delta(reasoning: String, content: String)
    case tool(index: Int, id: String?, name: String?, arguments: String?)
}

/// OpenAI-compatible client for omlx: streaming chat (with tool calls) + whisper transcription.
final class OmlxClient {
    let baseURL: URL
    var chatModel: String
    var sttModel: String
    /// Every model id the server reports (for the dropdown).
    private(set) var availableModels: [String] = []

    init(baseURL: String, chatModel: String, sttModel: String) {
        self.baseURL = URL(string: baseURL) ?? URL(string: "http://localhost:8000")!
        self.chatModel = chatModel
        self.sttModel = sttModel
    }

    struct ModelInfo: Decodable {
        struct Data: Decodable { let id: String }
        let data: [Data]
    }

    /// Fetch /v1/models, populate availableModels, and resolve chat + STT defaults.
    func discoverModels() async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        req.timeoutInterval = 5
        let (data, _) = try await URLSession.shared.data(for: req)
        let list = try JSONDecoder().decode(ModelInfo.self, from: data)
        let ids = list.data.map { $0.id }
        availableModels = ids
        if chatModel.isEmpty || !ids.contains(chatModel) {
            chatModel = ids.first ?? ""
        }
        if sttModel.isEmpty || !ids.contains(sttModel) {
            sttModel = ids.first { $0.lowercased().contains("whisper") } ?? ""
        }
    }

    /// Stream a chat completion as events. Tool-call fragments arrive via `.tool` and must be
    /// accumulated by index by the caller (first fragment carries id+name, later ones append args).
    func streamChat(
        messages: [[String: Any]],
        tools: [[String: Any]]? = nil,
        temperature: Double? = nil,
        maxTokens: Int? = nil
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var body: [String: Any] = [
                        "model": chatModel,
                        "messages": messages,
                        "stream": true,
                    ]
                    if let temperature { body["temperature"] = temperature }
                    if let maxTokens { body["max_tokens"] = maxTokens }
                    if let tools, !tools.isEmpty { body["tools"] = tools }

                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)
                    req.timeoutInterval = 300

                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        var errBody = ""
                        for try await line in bytes.lines { errBody += line }
                        throw OmlxError.http(http.statusCode, String(errBody.prefix(400)))
                    }

                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let json = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                              let choices = obj["choices"] as? [[String: Any]],
                              let delta = choices.first?["delta"] as? [String: Any] else { continue }

                        let reasoning = (delta["reasoning_content"] as? String) ?? ""
                        let content = (delta["content"] as? String) ?? ""
                        if !reasoning.isEmpty || !content.isEmpty {
                            continuation.yield(.delta(reasoning: reasoning, content: content))
                        }

                        if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                            for td in toolDeltas {
                                let idx = (td["index"] as? Int) ?? 0
                                let id = td["id"] as? String
                                var name: String?
                                var args: String?
                                if let fn = td["function"] as? [String: Any] {
                                    name = fn["name"] as? String
                                    args = fn["arguments"] as? String
                                }
                                if id != nil || name != nil || args != nil {
                                    continuation.yield(.tool(index: idx, id: id, name: name, arguments: args))
                                }
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Transcribe WAV data with the whisper model via /v1/audio/transcriptions.
    func transcribe(wavData: Data) async throws -> String {
        let boundary = "VeilBoundary\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("model", sttModel)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: baseURL.appendingPathComponent("v1/audio/transcriptions"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 120

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let msg = String(data: data.prefix(400), encoding: .utf8) ?? "unknown error"
            throw OmlxError.http(http.statusCode, msg)
        }
        struct Tr: Decodable { let text: String }
        return (try? JSONDecoder().decode(Tr.self, from: data))?.text ?? ""
    }
}

enum OmlxError: LocalizedError {
    case http(Int, String)
    case noModel

    var errorDescription: String? {
        switch self {
        case .http(let code, let msg): return "omlx error \(code): \(msg)"
        case .noModel: return "No model available on omlx. Is a model loaded?"
        }
    }
}