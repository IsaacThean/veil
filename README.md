# Veil

A Spotlight-style, invisible-to-screen-share AI assistant for macOS, backed by a local omlx server (OpenAI-compatible MLX inference, brew-installed) on `localhost:8000`. Summon it with a global hotkey, talk to it by voice or text, and it can use tools (MCP servers) to search the web, read pages, and more.

## Features

- **Summon/unsummon like Spotlight** — global hotkey (default `⌥Space` / Option+Space), `Esc` to dismiss. No Dock icon, no ⌘-Tab entry (`LSUIElement`).
- **Spotlight-style UI** — when there are no messages, Veil shows a minimal 620×64 input bar. As soon as a conversation starts, the window **grows with the streaming response** (tracking the transcript's content height) until it reaches the full 720×500 chat size. Clearing the conversation shrinks it back.
- **Markdown rendering** — assistant replies render `**bold**`, `*italic*`, `` `code` ``, ~~strikethrough~~, links, and fenced code blocks (monospace panels).
- **Copy & paste** — select any text and ⌘C, hover a message for a per-message copy button, or right-click → Copy. ⌘V works in the input field.
- **Invisible on screen share** — the panel uses `NSWindow.sharingType = .none`, so it is excluded from ScreenCaptureKit-based capture (Zoom, Google Meet, QuickTime, Teams display/window share). See caveats below.
- **Local speech-to-text** — press the mic, speak, and Veil records via `AVAudioEngine`, converts to 16 kHz mono WAV, and transcribes with a local Whisper model through omlx (`/v1/audio/transcriptions`).
- **Model dropdown** — switch chat models at runtime from the chat header. Models are discovered from the omlx server.
- **Tool calling via MCP** — Veil speaks the Model Context Protocol (stdio JSON-RPC 2.0). Any MCP server configured in Settings is exposed to the model as OpenAI function tools, and the model can call them in a loop until it produces a final answer.
- **agent-browser preset** — [agent-browser](https://github.com/vercel-labs/agent-browser) is seeded on first run, giving Veil 33 browser tools (open, read, snapshot, click, fill, eval, …) so it can search and read the web.
- **Settings** — temperature, max tokens, panel opacity, system prompt, and full MCP server management (add/edit/enable/remove), all persisted to `~/.config/veil/config.json`.
- **Screen attach** — attach the current screen as image context for the vision model.

## Requirements

- macOS (built against the macOS 27 SDK; arm64)
- [omlx](https://omlx.ai) running locally on `http://localhost:8000` with at least one chat model and a Whisper STT model
- Swift 5.9+ toolchain (Xcode)
- Optional: `agent-browser` (`npm i -g agent-browser` or brew) for web tools

## Build & run

```sh
cd ~/veil
bash build.sh
```

`build.sh` compiles a release binary, assembles `build/Veil.app` (with `LSUIElement=true`), ad-hoc codesigns it with identifier `local.veil.app` (stable bundle id for TCC permissions), kills any running instance, and relaunches it.

Press `⌥Space` to summon, `Esc` to dismiss.

## Configuration

Stored at `~/.config/veil/config.json` (created on first run):

| Key | Default | Meaning |
|---|---|---|
| `baseURL` | `http://localhost:8000` | omlx server URL |
| `chatModel` | `""` (auto) | Chat model id; empty = first discovered model |
| `sttModel` | `""` (auto) | Whisper model id; empty = first model containing "whisper" |
| `systemPrompt` | Veil concise assistant | System prompt |
| `hotkeyKeyCode` / `hotkeyModifiers` | 49 / 2048 | Global hotkey (Space + Option) via Carbon `RegisterEventHotKey` |
| `temperature` | 0.7 | Sampling temperature |
| `maxTokens` | 2048 | Max completion tokens |
| `panelOpacity` | 0.75 | Window opacity (0.3–1.0); lower = more see-through |
| `mcpServers` | agent-browser on first run | MCP server list |

MCP server entry shape:

```json
{
  "id": "<uuid>",
  "name": "agent-browser",
  "command": "agent-browser",
  "args": ["mcp"],
  "env": {},
  "enabled": true
}
```

Commands are resolved against `PATH` plus common install dirs (`/opt/homebrew/bin`, `/usr/local/bin`, …) because apps launched via `open` get a minimal launchd PATH.

## Architecture

| File | Role |
|---|---|
| `VeilApp.swift` | AppDelegate, NSPanel (nonactivating, `sharingType = .none`, level above main menu), hotkey, Esc monitor, Spotlight↔chat resize, config seeding, debug trigger file |
| `ChatModel.swift` | `@MainActor` chat state; tool-call loop (up to 8 rounds), message building, MCP wiring |
| `OmlxClient.swift` | OpenAI-compatible client: model discovery, SSE streaming (`StreamEvent` deltas + tool-call fragments), Whisper transcription |
| `MCPManager.swift` | MCP stdio client: spawns server processes, newline-delimited JSON-RPC 2.0 handshake (`initialize` → `notifications/initialized` → `tools/list`), tool index, `tools/call` |
| `ChatView.swift` | SwiftUI UI: Spotlight layout (empty state) vs chat layout (transcript, model dropdown, mic, settings) |
| `SettingsView.swift` | Settings sheet: model params, appearance, system prompt, MCP server CRUD |
| `AudioRecorder.swift` | `AVAudioEngine` mic capture → 16 kHz mono Int16 WAV with manual header |
| `Config.swift` | Codable config with tolerant decoding |
| `HotKeyManager.swift` | Carbon hotkey registration |
| `DebugLog.swift` | Timestamped log to `/tmp/veil_debug.log` |

### Tool-calling flow

1. User message is sent to `/v1/chat/completions` with all MCP tools as OpenAI function tools.
2. The stream yields `delta` (reasoning/content text) and `tool` fragments (accumulated by index into complete `tool_calls`).
3. If the assistant requested tool calls, each is executed against the owning MCP server (`tools/call`), results are appended as `role: "tool"` messages, and the loop repeats.
4. When the model produces no tool calls, the turn ends with the final answer. Tool-result messages are kept for the API but hidden from the transcript UI.

### Invisibility: how it works and its limits

`NSWindow.sharingType = .none` tells Window Server to exclude the window from ScreenCaptureKit content filters. This hides Veil from:

- Zoom / Meet / Teams **display share and window share** (SCK-based)
- QuickTime screen recording
- Screenshot-driven automation that uses SCK

It does **not** hide Veil from:

- Capture methods that read the framebuffer directly (HDMI capture cards)
- Some older capture paths that bypass SCK filters
- Accessibility-based inspection (the window still exists in the window list — `CGWindowListCopyWindowInfo` shows it)

### Debug triggers

When Event Synthesizing/Accessibility permissions are unavailable, Veil polls `/tmp/veil_cmd`; writing a command triggers it:

```sh
echo "toggle" > /tmp/veil_cmd   # toggle/show/hide/settings/clear
echo "ask <text>" > /tmp/veil_cmd  # inject a chat message
```

Debug log: `/tmp/veil_debug.log`.

## Caveats

- Ad-hoc codesign means TCC permissions (Screen Recording, Microphone) are tied to the `local.veil.app` bundle id; rebuilds keep the same id so permissions persist.
- The global hotkey uses Carbon `RegisterEventHotKey` — physical keypresses are reliable; synthesized events may not be without Event Synthesizing permission.
- MCP servers are restarted whenever the server list changes in Settings; a server that fails to start is logged and skipped.