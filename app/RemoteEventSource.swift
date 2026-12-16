import AppKit
import CoreGraphics

/// Quartz's default suppression window restarts on every posted event. A stream
/// of pointer moves, wheel events or repeated keys can outlast a physical click.
/// Configure our own sources only, including the separate synthetic drag state.
enum RemoteEventSource {
    static func make(_ state: CGEventSourceStateID = .combinedSessionState) -> CGEventSource? {
        guard let source = CGEventSource(stateID: state) else { return nil }
        source.localEventsSuppressionInterval = 0
        let local: CGEventFilterMask = [
            .permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents
        ]
        source.setLocalEventsFilterDuringSuppressionState(
            local, state: .eventSuppressionStateSuppressionInterval
        )
        source.setLocalEventsFilterDuringSuppressionState(
            local, state: .eventSuppressionStateRemoteMouseDrag
        )
        return source
    }

    // The MT callback and main queue create events independently. Never share
    // a mutable CGEventSource between them.

    static func mouse(_ type: CGEventType, at point: CGPoint,
                      button: CGMouseButton = .left) -> CGEvent? {
        guard let pointer = make() else { return nil }
        return CGEvent(mouseEventSource: pointer, mouseType: type,
                       mouseCursorPosition: point, mouseButton: button)
    }

    static func scroll(x: Int32, y: Int32) -> CGEvent? {
        guard let pointer = make() else { return nil }
        return CGEvent(scrollWheelEvent2Source: pointer, units: .pixel, wheelCount: 2,
                       wheel1: y, wheel2: x, wheel3: 0)
    }

    // NX encodes autorepeat in the lowest bit, with no intervening up event.
    static func media(_ code: Int32, edge: HeldButtonEdge) -> CGEvent? {
        let flags = ((edge.isDown ? 0xa : 0xb) << 8) | (edge.isRepeat ? 1 : 0)
        guard let source = make(), let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
            subtype: 8, data1: Int(code << 16) | flags, data2: -1
        )?.cgEvent else { return nil }
        event.setSource(source)
        return event
    }
}
