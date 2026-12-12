import SwiftUI

/// Settings sheet: model generation params, appearance, system prompt, and MCP server tooling.
struct SettingsView: View {
    @ObservedObject var model: ChatModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    modelParamsSection
                    appearanceSection
                    promptSection
                    mcpSection
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 540)
    }

    private var header: some View {
        HStack {
            Text("Settings").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button(action: { dismiss() }) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Model params

    private var modelParamsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Model parameters")
            HStack {
                Text("Temperature")
                Spacer()
                Text(String(format: "%.2f", model.config.temperature))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(
                value: binding(\.temperature, in: 0...2),
                in: 0...2
            )
            HStack {
                Text("Max tokens")
                Spacer()
                TextField(
                    "",
                    value: binding(\.maxTokens),
                    format: .number
                )
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
            }
        }
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Appearance")
            HStack {
                Text("Window opacity")
                Spacer()
                Text(String(format: "%.0f%%", model.config.panelOpacity * 100))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(
                value: binding(\.panelOpacity, in: 0.3...1.0),
                in: 0.3...1.0
            )
            Text("Lower = more see-through overlay.")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }

    // MARK: - System prompt

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("System prompt")
            TextEditor(text: Binding(
                get: { model.config.systemPrompt },
                set: { model.config.systemPrompt = $0; model.persistConfig() }
            ))
            .font(.system(size: 12))
            .frame(height: 90)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.15)))
        }
    }

    // MARK: - MCP tools

    private var mcpSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionLabel("Skills & MCP tools")
                Spacer()
                Button(action: addAgentBrowser) {
                    Label("agent-browser", systemImage: "plus.circle")
                }
                .buttonStyle(.borderless)
                .help("Add the agent-browser MCP server for web search")
            }
            Text("Veil launches each server as a subprocess and exposes its tools to the model.")
                .font(.caption).foregroundStyle(.tertiary)

            if model.config.mcpServers.isEmpty {
                Text("No MCP servers configured.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.config.mcpServers.enumerated()), id: \.element.id) { index, server in
                    serverRow(index: index, server: server)
                }
            }

            Button(action: addServer) {
                Label("Add server…", systemImage: "plus")
            }
            .buttonStyle(.borderless)

            HStack {
                Spacer()
                Text("\(model.mcp.allTools.count) tools loaded")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func serverRow(index: Int, server: MCPServerConfig) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(isOn: Binding(
                    get: { model.config.mcpServers[index].enabled },
                    set: { model.config.mcpServers[index].enabled = $0; model.persistConfig(); model.reloadMCP() }
                )) {
                    TextField("Name", text: Binding(
                        get: { model.config.mcpServers[index].name },
                        set: { model.config.mcpServers[index].name = $0; model.persistConfig() }
                    ))
                }
                Button(action: { removeServer(at: index) }) {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            TextField("Command", text: Binding(
                get: { model.config.mcpServers[index].command },
                set: { model.config.mcpServers[index].command = $0; model.persistConfig(); model.reloadMCP() }
            ))
            .font(.system(size: 12))
            TextField("Args (space-separated)", text: Binding(
                get: { model.config.mcpServers[index].args.joined(separator: " ") },
                set: {
                    model.config.mcpServers[index].args = $0.split(separator: " ").map(String.init)
                    model.persistConfig()
                }
            ))
            .font(.system(size: 12))
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
        .cornerRadius(8)
    }

    // MARK: - Actions

    private func addAgentBrowser() {
        guard !model.config.mcpServers.contains(where: { $0.command == "agent-browser" }) else { return }
        model.config.mcpServers.append(
            MCPServerConfig(name: "agent-browser", command: "agent-browser", args: ["mcp"])
        )
        model.persistConfig()
        model.reloadMCP()
    }

    private func addServer() {
        model.config.mcpServers.append(
            MCPServerConfig(name: "new-server", command: "", args: [])
        )
        model.persistConfig()
    }

    private func removeServer(at index: Int) {
        guard model.config.mcpServers.indices.contains(index) else { return }
        model.config.mcpServers.remove(at: index)
        model.persistConfig()
        model.reloadMCP()
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    /// KeyPath binding helper that persists on every change.
    private func binding<T>(_ keyPath: WritableKeyPath<VeilConfig, T>, in range: ClosedRange<T>? = nil) -> Binding<T> {
        Binding(
            get: { model.config[keyPath: keyPath] },
            set: { model.config[keyPath: keyPath] = $0; model.persistConfig() }
        )
    }
}