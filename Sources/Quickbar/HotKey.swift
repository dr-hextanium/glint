import Carbon.HIToolbox
import Synchronization

/// A key and its modifiers, in Carbon's codes (`kVK_Space`, `optionKey`).
struct KeyCombo: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
}

/// A system-wide hotkey. Works for as long as the object is kept. Create and release it on the main thread.
final class HotKey {
    private static let signature: OSType = 0x514B_4252 // "QKBR"
    private static let nextID = Atomic<UInt32>(1)

    private let id = HotKey.nextID.wrappingAdd(1, ordering: .relaxed).oldValue
    private let handler: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    /// Returns nil when the combo is taken, by this app or by another that holds it exclusively.
    init?(_ combo: KeyCombo, handler: @escaping @MainActor () -> Void) {
        self.handler = handler

        let registered = RegisterEventHotKey(
            combo.keyCode, combo.modifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetEventDispatcherTarget(), OptionBits(kEventHotKeyExclusive), &hotKeyRef)
        guard registered == noErr else { return nil }

        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetEventDispatcherTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue()
            return hotKey.handle(event)
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef)
        guard installed == noErr else { return nil }
    }

    deinit {
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
    }

    /// The event macOS sends when this hotkey is pressed, stamped with the current time. For tests and the benchmark.
    func makePressEvent() -> EventRef? {
        var event: EventRef?
        guard CreateEvent(
            nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
            GetCurrentEventTime(), EventAttributes(kEventAttributeNone), &event) == noErr else { return nil }
        var id = EventHotKeyID(signature: Self.signature, id: id)
        SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &id)
        return event
    }

    /// Every hotkey sees every press, so each one answers only to its own ID.
    private func handle(_ event: EventRef?) -> OSStatus {
        var pressedID = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &pressedID)
        guard status == noErr, pressedID.signature == Self.signature, pressedID.id == id else {
            return OSStatus(eventNotHandledErr)
        }
        let handler = handler
        MainActor.assumeIsolated { handler() }
        return noErr
    }
}
