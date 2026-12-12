import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon RegisterEventHotKey — works system-wide without
/// accessibility permissions, and survives even when our app is not active.
final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let hotKeyID = EventHotKeyID(signature: OSType(0x5645494C), id: 1) // "VEIL"
    var onTrigger: (() -> Void)?

    // C callback bridge
    private static var shared: HotKeyManager?
    private static let callback: EventHandlerUPP = { _, event, userData -> OSStatus in
        guard let userData else { return noErr }
        let mgr = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        DebugLog.write("hotkey fired")
        mgr.onTrigger?()
        return noErr
    }

    init() {
        HotKeyManager.shared = self
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), Self.callback, 1, &spec,
                            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }

    deinit {
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
    }

    func register(keyCode: UInt32, carbonModifiers: UInt32) {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        let status = RegisterEventHotKey(keyCode, carbonModifiers, hotKeyID,
                            GetEventDispatcherTarget(), 0, &hotKeyRef)
        DebugLog.write("RegisterEventHotKey status=\(status) keyCode=\(keyCode) mods=\(carbonModifiers)")
    }
}