import AppKit
import Carbon.HIToolbox

/// System-wide keyboard shortcuts (they work while another app is in front).
final class HotKeys {
    static let shared = HotKeys()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef?] = []
    private var installed = false

    /// Registers ⌥⌘ + the key with the given virtual key code.
    func register(id: UInt32, keyCode: Int, action: @escaping () -> Void) {
        installHandlerIfNeeded()
        handlers[id] = action
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x41445A53), id: id) // 'ADZS'
        RegisterEventHotKey(
            UInt32(keyCode), UInt32(cmdKey | optionKey), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }

    private func installHandlerIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let pressed = id.id
            DispatchQueue.main.async { HotKeys.shared.handlers[pressed]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
