import Carbon.HIToolbox
import Foundation

/// Registers optional system-wide Carbon hotkeys so users can pause tracking,
/// toggle a focus session, or open the quick-note / dashboard panel from any app.
@MainActor
final class GlobalHotkeyManager {
    enum Action: UInt32, CaseIterable, Sendable {
        case togglePause = 1   // ⌃⌥P
        case toggleFocus = 2   // ⌃⌥F
        case quickNote = 3     // ⌃⌥N

        var label: String {
            switch self {
            case .togglePause: "Pause / Resume Tracking"
            case .toggleFocus: "Start / End Focus Session"
            case .quickNote: "Open Quick Note"
            }
        }

        var shortcutDisplay: String {
            switch self {
            case .togglePause: "⌃⌥P"
            case .toggleFocus: "⌃⌥F"
            case .quickNote: "⌃⌥N"
            }
        }

        var keyCode: UInt32 {
            switch self {
            case .togglePause: UInt32(kVK_ANSI_P)
            case .toggleFocus: UInt32(kVK_ANSI_F)
            case .quickNote: UInt32(kVK_ANSI_N)
            }
        }
    }

    private static let signature: OSType = 0x4C554D4E // "LUMN"
    private static weak var activeInstance: GlobalHotkeyManager?

    private var handlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var onAction: ((Action) -> Void)?
    private(set) var isRegistered = false

    func register(onAction: @escaping (Action) -> Void) {
        unregister()
        self.onAction = onAction
        Self.activeInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard err == noErr,
                  hotKeyID.signature == GlobalHotkeyManager.signature,
                  let action = Action(rawValue: hotKeyID.id)
            else { return noErr }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    GlobalHotkeyManager.activeInstance?.onAction?(action)
                }
            }
            return noErr
        }

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &handlerRef
        )
        guard status == noErr else { return }

        let modifiers = UInt32(controlKey | optionKey)
        for action in Action.allCases {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let regStatus = RegisterEventHotKey(
                action.keyCode,
                modifiers,
                id,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if regStatus == noErr {
                hotKeyRefs.append(ref)
            }
        }
        isRegistered = !hotKeyRefs.isEmpty
    }

    func unregister() {
        for ref in hotKeyRefs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRefs.removeAll()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
        onAction = nil
        isRegistered = false
    }
}
