import Carbon.HIToolbox
import MoobilityCore

/// Global shortcuts via Carbon (needs no Input Monitoring permission and consumes the key press).
final class HotKey: @unchecked Sendable {
    enum Slot: UInt32, CaseIterable {
        case replay = 1
        case backgroundOnly = 2
    }

    var onPress: (() -> Void)?
    var onSlotPress: ((Slot) -> Void)?

    private var registered: [Slot: EventHotKeyRef] = [:]
    private var registeredCombos: [Slot: HotKeyCombo] = [:]
    private var handler: EventHandlerRef?

    init() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            let slot = Slot(rawValue: hotKeyID.id) ?? .replay
            DispatchQueue.main.async {
                if slot == .replay { hotKey.onPress?() }
                hotKey.onSlotPress?(slot)
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    deinit {
        for ref in registered.values {
            UnregisterEventHotKey(ref)
        }
        if let handler {
            RemoveEventHandler(handler)
        }
    }

    /// Registers a shortcut for the given slot. Returns false if registration failed; the previous combo stays active.
    func register(_ combo: HotKeyCombo, for slot: Slot = .replay) -> Bool {
        if combo == registeredCombos[slot] { return true }
        var created: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x4D43_616D), id: slot.rawValue)  // 'MCam'
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &created)
        guard status == noErr, let created else { return false }
        if let existing = registered[slot] { UnregisterEventHotKey(existing) }
        registered[slot] = created
        registeredCombos[slot] = combo
        return true
    }

    func unregister(_ slot: Slot) {
        if let existing = registered.removeValue(forKey: slot) {
            UnregisterEventHotKey(existing)
        }
        registeredCombos[slot] = nil
    }
}
