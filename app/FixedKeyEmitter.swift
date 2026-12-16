import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Emits only the keyboard actions owned by SiriRemote's fixed button layout.
///
/// Keeping this API typed prevents hand-edited strings from reintroducing the retired generic
/// shortcut engine. Held/repeating keys use HeldButtonEmitter instead of this tap-only path.
enum FixedKeyEmitter {
    @MainActor
    static func tapMedia(_ button: FixedRemoteButton) {
        let code: Int32
        switch button {
        case .playPause: code = NX_KEYTYPE_PLAY
        case .mute: code = NX_KEYTYPE_MUTE
        default: return
        }
        guard let down = RemoteEventSource.media(code, edge: .down),
              let up = RemoteEventSource.media(code, edge: .up) else { return }
        down.post(tap: .cgSessionEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            up.post(tap: .cgSessionEventTap)
        }
    }

    private struct Modifier {
        let keyCode: CGKeyCode
        let flag: CGEventFlags
    }

    private static let control = Modifier(
        keyCode: CGKeyCode(kVK_Control),
        flag: CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x1)
    )
    private static let command = Modifier(
        keyCode: CGKeyCode(kVK_Command),
        flag: CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
    )

    static func sendReturn() {
        post(CGKeyCode(kVK_Return), modifiers: [])
    }

    static func lockScreen() {
        post(CGKeyCode(kVK_ANSI_Q), modifiers: [control, command])
    }

    private static func post(_ keyCode: CGKeyCode, modifiers: [Modifier]) {
        guard let source = RemoteEventSource.make() else { return }
        var flags: CGEventFlags = []
        var events: [CGEvent] = []
        func append(_ code: CGKeyCode, down: Bool) -> Bool {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            else { return false }
            event.flags = flags
            events.append(event)
            return true
        }

        // Construct the entire chord before posting any modifiers or the lock-screen Q.
        for modifier in modifiers {
            flags.insert(modifier.flag)
            guard append(modifier.keyCode, down: true) else { return }
        }
        guard append(keyCode, down: true), append(keyCode, down: false) else { return }
        for modifier in modifiers.reversed() {
            flags.remove(modifier.flag)
            guard append(modifier.keyCode, down: false) else { return }
        }
        for event in events { event.post(tap: .cghidEventTap) }
    }
}
