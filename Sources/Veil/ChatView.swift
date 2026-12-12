import SwiftUI
import Combine

/// Translucent blur background for the floating card.
struct VeilBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct ChatView: View {
    @ObservedObject var model: ChatModel
    @FocusState private var inputFocused: Bool
    @State private var showSettings = false

    var body: some View {
        Group {
            if model.messages.isEmpty {
                spotlightLayout
            } else {
                chatLayout
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeilBlur())
        .onAppear { inputFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("veil.openSettings"))) { _ in
            showSettings = true
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model)
        }
    }

    // MARK: - Spotlight-style minimal layout (no messages yet)

    private var spotlightLayout: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                TextField("Ask Veil…", text: $model.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...3)
                    .focused($inputFocused)
                    .onSubmit { model.send() }
                micButton
                sendButton
                settingsButton
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            if !model.statusNote.isEmpty {
                statusNoteView.padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    // MARK: - Full chat layout

    private var chatLayout: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(.white.opacity(0.08))
            transcript
            if !model.statusNote.isEmpty { statusNoteView.padding(.horizontal, 12).padding(.bottom, 4) }
            if model.attachedImage != nil { attachmentBar }
            inputBar
        }
    }

    private var statusNoteView: some View {
        Text(model.statusNote)
            .font(.caption)
            .foregroundStyle(.orange)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.statusNote.isEmpty ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text("Veil")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            modelMenu
            Spacer()
            if model.isRecording {
                Text("listening…")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }
            settingsButton
            Button(action: { model.clear() }) {
                Image(systemName: "trash").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Clear conversation")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// Model dropdown in the top bar.
    private var modelMenu: some View {
        Menu {
            if model.availableModels.isEmpty {
                Text("No models found").foregroundStyle(.secondary)
            } else {
                ForEach(model.availableModels, id: \.self) { id in
                    Button(action: { model.setModel(id) }) {
                        HStack {
                            Text(id)
                            if id == model.client.chatModel {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 10))
                Text(shortModelName(model.client.chatModel))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.08))
            .cornerRadius(6)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch chat model")
    }

    private func shortModelName(_ id: String) -> String {
        // Show a compact, recognizable label for long model ids.
        if id.isEmpty { return "no model" }
        if id.count <= 24 { return id }
        let prefix = id.prefix(14)
        let suffix = id.suffix(6)
        return "\(prefix)…\(suffix)"
    }

    private var settingsButton: some View {
        Button(action: { showSettings = true }) {
            Image(systemName: "gearshape").font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Settings")
    }

    private var micButton: some View {
        Button(action: { model.toggleRecording() }) {
            Image(systemName: model.isRecording ? "stop.circle.fill" : "mic")
                .foregroundStyle(model.isRecording ? .red : .secondary)
                .scaleEffect(model.isRecording ? 1 + CGFloat(model.micLevel) * 0.35 : 1)
        }
        .buttonStyle(.plain)
        .help(model.client.sttModel.isEmpty ? "Record (no whisper model found)" : "Speak — whisper transcribes into the box")
    }

    private var sendButton: some View {
        Button(action: { model.send() }) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(model.input.isEmpty && model.attachedImage == nil ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .disabled(model.isStreaming)
        .keyboardShortcut(.defaultAction)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // VStack (not Lazy) so the intrinsic content height is always accurate —
                // VeilApp uses it to grow the window with the streaming response.
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(visibleMessages) { msg in
                        Bubble(message: msg)
                            .id(msg.id)
                    }
                    if model.isStreaming {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("thinking…").font(.caption).foregroundStyle(.secondary)
                        }
                        .id("streaming")
                    }
                }
                .padding(14)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: ContentHeightKey.self, value: geo.size.height)
                })
            }
            .onPreferenceChange(ContentHeightKey.self) { h in
                DispatchQueue.main.async { model.contentHeight = h }
            }
            .onChange(of: model.messages.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.messages.last?.content.count ?? 0) { _, _ in scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    /// Hide internal tool-result messages from the transcript; keep them for the API.
    private var visibleMessages: [ChatMessage] {
        model.messages.filter { $0.role != .tool }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) {
            if model.isStreaming {
                proxy.scrollTo("streaming", anchor: .bottom)
            } else if let last = model.messages.last {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    private var attachmentBar: some View {
        HStack {
            if let img = model.attachedImage, let ns = NSImage(data: img) {
                Image(nsImage: ns)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 44)
                    .cornerRadius(6)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.2)))
            }
            Text("screen attached").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(action: { model.attachedImage = nil }) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button(action: { model.captureScreen() }) {
                Image(systemName: "paperclip")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Attach current screen (VLM context)")

            micButton

            TextField("Ask Veil…", text: $model.input, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($inputFocused)
                .onSubmit { model.send() }

            sendButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Preference key carrying the transcript's intrinsic content height.
private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct Bubble: View {
    let message: ChatMessage
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        switch message.role {
        case .user:
            HStack(alignment: .center, spacing: 6) {
                Spacer(minLength: 60)
                if hovering && !message.content.isEmpty { copyButton }
                VStack(alignment: .trailing, spacing: 4) {
                    if message.hasImage {
                        Label("screen attached", systemImage: "photo")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text(message.content)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.85))
                        .foregroundStyle(.white)
                        .cornerRadius(12)
                }
            }
            .onHover { hovering = $0 }
            .contextMenu { copyMenuItem }
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                if !message.reasoning.isEmpty && message.content.isEmpty {
                    Text(message.reasoning)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(3)
                }
                if !message.content.isEmpty {
                    MarkdownText(text: message.content)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(message.isError ? Color.red.opacity(0.25) : Color.white.opacity(0.08))
                        .cornerRadius(12)
                }
                if !message.toolCalls.isEmpty {
                    ForEach(message.toolCalls) { tc in
                        Label {
                            Text(tc.name).font(.system(size: 11, weight: .medium))
                        } icon: {
                            Image(systemName: "wrench.and.screwdriver").font(.system(size: 10))
                        }
                        .foregroundStyle(.tertiary)
                    }
                }
                if hovering && !message.content.isEmpty { copyButton }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onHover { hovering = $0 }
            .contextMenu { copyMenuItem }
        case .tool, .system:
            EmptyView()
        }
    }

    private var copyButton: some View {
        Button(action: copyContent) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11))
                .foregroundStyle(copied ? .green : .secondary)
        }
        .buttonStyle(.plain)
        .help(copied ? "Copied" : "Copy message")
    }

    private var copyMenuItem: some View {
        Button(action: copyContent) {
            Label("Copy", systemImage: "doc.on.doc")
        }
    }

    private func copyContent() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.content, forType: .string)
        withAnimation { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation { copied = false }
        }
    }
}

/// Renders assistant text as markdown: fenced code blocks become monospace panels,
/// and inline **bold**, *italic*, `code`, ~~strikethrough~~ and [links](url) are
/// formatted via AttributedString markdown parsing.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if block.isCode {
                    Text(verbatim: block.text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.black.opacity(0.35))
                        .cornerRadius(8)
                } else {
                    Text(block.attr)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private struct Block {
        var isCode: Bool
        var text: String
        var attr: AttributedString
    }

    private var blocks: [Block] { Self.parse(text) }

    private static func parse(_ input: String) -> [Block] {
        var blocks: [Block] = []
        var textLines: [String] = []
        var codeLines: [String] = []
        var inCode = false

        func flushText() {
            let joined = textLines.joined(separator: "\n")
            textLines = []
            if joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)
            let attr = (try? AttributedString(markdown: joined, options: options))
                ?? AttributedString(joined)
            blocks.append(Block(isCode: false, text: joined, attr: attr))
        }

        for line in input.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode {
                    blocks.append(Block(isCode: true, text: codeLines.joined(separator: "\n"),
                                        attr: AttributedString()))
                    codeLines = []
                    inCode = false
                } else {
                    flushText()
                    inCode = true
                }
                continue
            }
            if inCode { codeLines.append(line) } else { textLines.append(line) }
        }
        if inCode {
            // Unterminated fence (e.g. mid-stream) — render what we have as code.
            blocks.append(Block(isCode: true, text: codeLines.joined(separator: "\n"),
                                attr: AttributedString()))
        } else {
            flushText()
        }
        return blocks
    }
}