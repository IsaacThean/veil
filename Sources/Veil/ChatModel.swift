import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class ChatModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var input: String = ""
    @Published var isStreaming = false
    @Published var isRecording = false
    @Published var micLevel: Float = 0
    @Published var attachedImage: Data?
    @Published var statusNote: String = ""
    @Published var availableModels: [String] = []
    @Published var config: VeilConfig
    /// Intrinsic height of the transcript content, reported by the view so the
    /// window can grow with the streaming response instead of jumping to full size.
    @Published var contentHeight: CGFloat = 0

    let client: OmlxClient
    let mcp = MCPManager()
    private let recorder = AudioRecorder()
    private var streamTask: Task<Void, Never>?
    var onHide: (() -> Void)?
    /// Called after config is persisted (Veil uses it to re-apply window opacity etc).
    var onPersisted: (() -> Void)?

    var systemPrompt: String { config.systemPrompt }

    init(config: VeilConfig) {
        self.config = config
        client = OmlxClient(baseURL: config.baseURL, chatModel: config.chatModel, sttModel: config.sttModel)
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in self?.micLevel = level }
        }
        Task { await discover() }
        Task { await mcp.load(servers: config.mcpServers) }
    }

    func discover() async {
        do {
            try await client.discoverModels()
            availableModels = client.availableModels
            statusNote = ""
        } catch {
            statusNote = "Cannot reach omlx at \(client.baseURL.host ?? "?"):\(client.baseURL.port ?? 8000)"
        }
    }

    /// Switch the active chat model (from the dropdown) and persist.
    func setModel(_ modelId: String) {
        client.chatModel = modelId
        config.chatModel = modelId
        config.save()
    }

    /// Persist config and notify the app (used for live opacity changes).
    func persistConfig() {
        config.save()
        onPersisted?()
    }

    /// Restart MCP servers after the user changes the server list in Settings.
    func reloadMCP() {
        Task { await mcp.load(servers: config.mcpServers) }
    }

    // MARK: - Chat

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || attachedImage != nil, !isStreaming else { return }

        let imageData = attachedImage
        messages.append(ChatMessage(role: .user, content: text, hasImage: imageData != nil))
        input = ""
        attachedImage = nil
        isStreaming = true

        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.runTurn(userImageData: imageData)
            self.isStreaming = false
            if self.statusNote.hasPrefix("Using ") { self.statusNote = "" }
        }
    }

    /// Runs one user turn, looping through tool calls until the model produces a final answer.
    private func runTurn(userImageData: Data?) async {
        var round = 0
        // Accumulate tool-call fragments for the current assistant message.
        while round < 8, !Task.isCancelled {
            round += 1
            let apiMessages = buildAPIMessages(imageData: userImageData)
            let tools = mcp.openAITools()
            let placeholder = ChatMessage(role: .assistant, content: "")
            messages.append(placeholder)

            var toolAccum: [Int: (id: String, name: String, args: String)] = [:]
            do {
                for try await event in client.streamChat(
                    messages: apiMessages,
                    tools: tools.isEmpty ? nil : tools,
                    temperature: config.temperature,
                    maxTokens: config.maxTokens
                ) {
                    if Task.isCancelled { break }
                    switch event {
                    case .delta(let reasoning, let content):
                        if let idx = messages.lastIndex(where: { $0.id == placeholder.id }) {
                            messages[idx].reasoning += reasoning
                            messages[idx].content += content
                        }
                    case .tool(let index, let id, let name, let args):
                        var e = toolAccum[index] ?? (id: "", name: "", args: "")
                        if let id, !id.isEmpty { e.id = id }
                        if let name { e.name += name }
                        if let args { e.args += args }
                        toolAccum[index] = e
                    }
                }
                if Task.isCancelled { break }

                let toolCalls: [ToolCall] = toolAccum.keys.sorted().map { idx in
                    let e = toolAccum[idx]!
                    let callId = e.id.isEmpty ? "call_\(UUID().uuidString.prefix(8))" : e.id
                    return ToolCall(id: callId, name: e.name, argumentsJSON: e.args)
                }

                if !toolCalls.isEmpty {
                    if let idx = messages.lastIndex(where: { $0.id == placeholder.id }) {
                        messages[idx].toolCalls = toolCalls
                    }
                    for tc in toolCalls {
                        await executeToolCall(tc)
                    }
                    continue // feed tool results back and ask again
                } else {
                    break // final answer
                }
            } catch {
                if let idx = messages.lastIndex(where: { $0.id == placeholder.id }) {
                    messages[idx].isError = true
                    messages[idx].content = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                }
                break
            }
        }
        let last = messages.last
        DebugLog.write("turn complete after \(round) round(s); final content \(last?.content.count ?? 0) chars")
    }

    private func executeToolCall(_ tc: ToolCall) async {
        guard let tool = mcp.allTools.first(where: { $0.name == tc.name }) else {
            messages.append(ChatMessage(role: .tool, content: "Unknown tool: \(tc.name)", toolCallId: tc.id, toolName: tc.name))
            return
        }
        statusNote = "Using \(tc.name)…"
        let args = ((try? JSONSerialization.jsonObject(with: Data(tc.argumentsJSON.utf8))) as? [String: Any]) ?? [:]
        do {
            let output = try await mcp.callTool(tool, arguments: args)
            messages.append(ChatMessage(role: .tool, content: output, toolCallId: tc.id, toolName: tc.name))
            DebugLog.write("tool \(tc.name) ok, \(output.count) chars")
        } catch {
            messages.append(ChatMessage(role: .tool, content: "Error: \(error.localizedDescription)", toolCallId: tc.id, toolName: tc.name))
            DebugLog.write("tool \(tc.name) failed: \(error.localizedDescription)")
        }
    }

    /// Rebuild the OpenAI message array from the transcript, including tool calls + tool results.
    private func buildAPIMessages(imageData: Data?) -> [[String: Any]] {
        var api: [[String: Any]] = [["role": "system", "content": config.systemPrompt]]
        let lastUserIdx = messages.lastIndex(where: { $0.role == .user })
        for (i, m) in messages.enumerated() {
            switch m.role {
            case .system:
                continue
            case .user:
                if i == lastUserIdx, let img = imageData {
                    var parts: [[String: Any]] = []
                    if !m.content.isEmpty { parts.append(["type": "text", "text": m.content]) }
                    let b64 = img.base64EncodedString()
                    parts.append(["type": "image_url", "image_url": ["url": "data:image/png;base64,\(b64)"]])
                    api.append(["role": "user", "content": parts])
                } else {
                    api.append(["role": "user", "content": m.content])
                }
            case .assistant:
                var msg: [String: Any] = ["role": "assistant", "content": m.content]
                if !m.toolCalls.isEmpty {
                    msg["tool_calls"] = m.toolCalls.map { tc -> [String: Any] in
                        ["id": tc.id, "type": "function",
                         "function": ["name": tc.name, "arguments": tc.argumentsJSON]]
                    }
                }
                api.append(msg)
            case .tool:
                api.append(["role": "tool", "tool_call_id": m.toolCallId, "content": m.content])
            }
        }
        return api
    }

    func stopStreaming() { streamTask?.cancel(); isStreaming = false }
    func clear() { messages = []; contentHeight = 0; stopStreaming() }

    // MARK: - Voice

    func toggleRecording() {
        if recorder.isRecording {
            guard let wav = recorder.stop() else { return }
            isRecording = false
            micLevel = 0
            Task {
                do {
                    let text = try await client.transcribe(wavData: wav)
                    if !text.isEmpty {
                        input += (input.isEmpty ? "" : " ") + text
                    }
                } catch {
                    statusNote = "STT failed: \((error as? LocalizedError)?.errorDescription ?? "\(error)")"
                }
            }
        } else {
            do {
                try recorder.start()
                isRecording = true
            } catch {
                statusNote = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    // MARK: - Screen capture (VLM context)

    func captureScreen() {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { return }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let captureConfig = SCStreamConfiguration()
                captureConfig.width = display.width
                captureConfig.height = display.height
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: captureConfig)
                let image = NSImage(cgImage: cgImage, size: NSSize(width: captureConfig.width, height: captureConfig.height))
                // Downscale to keep payload under omlx's 50MB / 2048px limits
                let maxWidth: CGFloat = 1600
                let scale = min(1, maxWidth / image.size.width)
                let target = NSSize(width: image.size.width * scale, height: image.size.height * scale)
                let scaled = NSImage(size: target)
                scaled.lockFocus()
                image.draw(in: NSRect(origin: .zero, size: target),
                           from: NSRect(origin: .zero, size: image.size),
                           operation: .copy, fraction: 1)
                scaled.unlockFocus()
                guard let tiff = scaled.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                attachedImage = png
                statusNote = ""
            } catch {
                statusNote = "Screen capture failed (check Screen Recording permission): \(error.localizedDescription)"
            }
        }
    }
}