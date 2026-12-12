import Foundation

/// One MCP (Model Context Protocol) server the user has configured. Veil launches
/// `command args...` as a subprocess and talks JSON-RPC over its stdio.
struct MCPServerConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var command: String
    var args: [String] = []
    var env: [String: String] = [:]
    var enabled: Bool = true
}

/// User-configurable settings, stored at ~/.config/veil/config.json
struct VeilConfig: Codable {
    /// Base URL of the omlx OpenAI-compatible server
    var baseURL: String = "http://localhost:8000"
    /// Model id for chat. Empty = auto-detect first model from /v1/models
    var chatModel: String = ""
    /// Model id for speech-to-text. Empty = auto-detect a whisper model from /v1/models
    var sttModel: String = ""
    var systemPrompt: String = """
    You are Veil, a concise and helpful AI assistant living in a floating overlay. \
    Answer directly and briefly. Use markdown sparingly.
    """
    /// Carbon virtual key code for the summon hotkey (49 = space)
    var hotkeyKeyCode: UInt32 = 49
    /// Carbon modifier flags (2048 = option, 256 = cmd, 4096 = control, 512 = shift)
    var hotkeyModifiers: UInt32 = 2048

    // MARK: - Model generation params
    var temperature: Double = 0.7
    var maxTokens: Int = 2048

    // MARK: - Appearance
    /// Window opacity (0...1). Lower = more see-through overlay.
    var panelOpacity: Double = 0.75

    // MARK: - Tools
    /// MCP servers exposed to the model as callable tools.
    var mcpServers: [MCPServerConfig] = []

    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/veil/config.json")
    }

    static func load() -> VeilConfig {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(VeilConfig.self, from: data) else {
            return VeilConfig()
        }
        return cfg
    }

    func save() {
        let dir = Self.configURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: Self.configURL, options: .atomic)
        }
    }

    // Tolerant decoding: missing keys fall back to defaults so adding fields later
    // never breaks an existing config file.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? baseURL
        chatModel = try c.decodeIfPresent(String.self, forKey: .chatModel) ?? chatModel
        sttModel = try c.decodeIfPresent(String.self, forKey: .sttModel) ?? sttModel
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? systemPrompt
        hotkeyKeyCode = try c.decodeIfPresent(UInt32.self, forKey: .hotkeyKeyCode) ?? hotkeyKeyCode
        hotkeyModifiers = try c.decodeIfPresent(UInt32.self, forKey: .hotkeyModifiers) ?? hotkeyModifiers
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? temperature
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens) ?? maxTokens
        panelOpacity = try c.decodeIfPresent(Double.self, forKey: .panelOpacity) ?? panelOpacity
        mcpServers = try c.decodeIfPresent([MCPServerConfig].self, forKey: .mcpServers) ?? mcpServers
    }
}