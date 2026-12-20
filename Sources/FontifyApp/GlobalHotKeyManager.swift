import Foundation
import AppKit
import Carbon

/// Registers a system-wide macOS hotkey (default: Control + Shift + I) using Carbon EventHotKey.
/// Avoid Control + Option + letter: window managers such as Magnet use those by default.
final class GlobalHotKeyManager: @unchecked Sendable {
    /// How the default shortcut is shown in the UI. Keep in sync with `register`'s defaults.
    static let defaultShortcutLabel = "⌃⇧I"

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var callback: (@Sendable () -> Void)?

    func register(keyCode: UInt32 = UInt32(kVK_ANSI_I), modifiers: UInt32 = UInt32(controlKey | shiftKey), handler: @escaping @Sendable () -> Void) {
        unregister()
        self.callback = handler

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                manager.callback?()
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x464E5459), id: 1) // 'FNTY'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        callback = nil
    }

    deinit {
        unregister()
    }
}
