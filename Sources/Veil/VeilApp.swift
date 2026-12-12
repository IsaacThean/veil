import AppKit
import Combine
import SwiftUI

/// Borderless, non-activating panel. Two key properties make Veil "invisible":
///  1. sharingType = .none  → ScreenCaptureKit (Zoom/Meet/QuickTime/Teams/OBS display
///     capture) skips this window entirely. This is Cluely's incognito trick.
///  2. .nonactivatingPanel + LSUIElement → no Dock icon, no ⌘-Tab entry, and the
///     menu bar never switches to "Veil" because the app never activates.
final class VeilPanel: NSPanel {
    override var canBecomeKey: Bool { true }   // so the text field can type
    override var canBecomeMain: Bool { false } // but never steal "main window" status
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: VeilPanel!
    private var hotKey: HotKeyManager!
    private var model: ChatModel!
    private var escMonitor: Any?
    private var globalKeyMonitor: Any?
    private var cmdTimer: Timer?
    private var lastCmdMtime: Date?
    private var cancellables = Set<AnyCancellable>()
    private var config = VeilConfig.load()

    // Spotlight (empty) vs full chat window sizes.
    private let spotlightSize = NSSize(width: 620, height: 64)
    private let chatSize = NSSize(width: 720, height: 500)

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Belt-and-suspenders with LSUIElement in Info.plist
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First run: seed a sensible default MCP server (agent-browser → web search).
        if !FileManager.default.fileExists(atPath: VeilConfig.configURL.path) {
            config.mcpServers = [MCPServerConfig(name: "agent-browser", command: "agent-browser", args: ["mcp"])]
            config.save()
        }

        model = ChatModel(config: config)
        model.onPersisted = { [weak self] in self?.applyConfig() }

        panel = VeilPanel(
            contentRect: NSRect(origin: .zero, size: spotlightSize),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1) // above menu bar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.sharingType = .none // ← the screen-share invisibility switch
        panel.isReleasedWhenClosed = false

        let hosting = NSHostingController(rootView: ChatView(model: model))
        hosting.sizingOptions = [] // don't let SwiftUI shrink the window to content
        panel.contentViewController = hosting
        panel.setContentSize(spotlightSize)
        panel.minSize = NSSize(width: 320, height: 56)
        panel.maxSize = NSSize(width: 1400, height: 1000)
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.cornerRadius = 16
        panel.contentView?.layer?.cornerCurve = .continuous
        panel.contentView?.layer?.masksToBounds = true
        panel.contentView?.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        panel.contentView?.layer?.borderWidth = 1

        applyConfig()

        // Global summon/unsummon hotkey (default ⌥Space)
        hotKey = HotKeyManager()
        hotKey.onTrigger = { [weak self] in self?.toggle() }
        hotKey.register(keyCode: config.hotkeyKeyCode, carbonModifiers: config.hotkeyModifiers)

        // Esc dismisses while the panel is key
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                self?.hide()
                return nil
            }
            return event
        }

        // Grow the window with the streaming response: track transcript content height
        // and resize continuously (capped at the full chat size); shrink to the
        // Spotlight bar when the conversation is empty.
        model.$contentHeight
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateWindowSize() }
            .store(in: &cancellables)
        model.$messages
            .map { $0.isEmpty }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateWindowSize() }
            .store(in: &cancellables)

        // Debug trigger: poll /tmp/veil_cmd and run "toggle"/"show"/"hide".
        cmdTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pollCommandFile()
        }

        positionPanel()
        panel.makeKeyAndOrderFront(nil)
        DebugLog.write("launched; panel visible=\(panel.isVisible) frame=\(panel.frame) alpha=\(panel.alphaValue)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.mcp.stopAll()
    }

    /// Apply persisted appearance settings (window opacity).
    private func applyConfig() {
        MainActor.assumeIsolated {
            panel.alphaValue = CGFloat(max(0.3, min(1.0, model.config.panelOpacity)))
        }
    }

    func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    func show() {
        positionPanel()
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        panel.orderOut(nil)
    }

    /// Runs commands written to /tmp/veil_cmd when the file's mtime changes.
    private func pollCommandFile() {
        let path = "/tmp/veil_cmd"
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return }
        if let last = lastCmdMtime, mtime <= last { return }
        lastCmdMtime = mtime
        let cmd = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd.hasPrefix("ask ") {
            show()
            if let model {
                MainActor.assumeIsolated {
                    model.input = String(cmd.dropFirst(4))
                    model.send()
                }
            }
        } else {
            switch cmd {
            case "toggle": toggle()
            case "show": show()
            case "hide": hide()
            case "settings": NotificationCenter.default.post(name: Notification.Name("veil.openSettings"), object: nil)
            case "clear":
                if let model {
                    MainActor.assumeIsolated { model.messages = []; model.input = "" }
                }
            default: break
            }
        }
    }

    /// Spotlight-style: horizontally centered, upper third of the main screen.
    private func positionPanel() {
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let size = panel.frame.size
        let x = frame.midX - size.width / 2
        let y = frame.maxY - size.height - frame.height * 0.18
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Chrome height added on top of transcript content: header + divider + input bar
    /// (+ slack for the status note / attachment bar).
    private let chromeHeight: CGFloat = 96
    /// Smallest the window may grow to once a conversation starts.
    private let minChatHeight: CGFloat = 170

    /// Compute the target window size from conversation state and resize to it.
    /// Empty conversation → Spotlight bar. Otherwise → grow with content, capped at
    /// the full chat size.
    private func updateWindowSize() {
        MainActor.assumeIsolated {
            let isEmpty = model.messages.isEmpty
            let targetSize: NSSize
            if isEmpty {
                targetSize = spotlightSize
            } else {
                let grown = model.contentHeight + chromeHeight
                let h = min(max(grown, minChatHeight), chatSize.height)
                targetSize = NSSize(width: chatSize.width, height: h)
            }
            resizeTo(targetSize)
        }
    }

    /// Resize the window, anchoring the top edge and keeping it horizontally centered
    /// so the transition feels natural.
    private func resizeTo(_ targetSize: NSSize) {
        let frame = panel.frame
        let oldSize = frame.size
        let topEdge = frame.origin.y + oldSize.height
        var newFrame = frame
        newFrame.size = targetSize
        newFrame.origin.x = frame.origin.x + (oldSize.width - targetSize.width) / 2
        newFrame.origin.y = topEdge - targetSize.height

        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            newFrame.origin.x = min(max(newFrame.origin.x, vf.minX), vf.maxX - newFrame.width)
            newFrame.origin.y = min(max(newFrame.origin.y, vf.minY), vf.maxY - newFrame.height)
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(newFrame, display: true)
        }
    }
}

@main
struct VeilApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}