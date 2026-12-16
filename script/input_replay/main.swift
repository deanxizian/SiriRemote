// The actual detector, input handler and touch callbacks run against synthetic
// devices. Replace every output adapter so the test cannot type, lock or click.
import AppKit

final class AppSwitcherKeyLatch {
    static var held = false
    var isActive: Bool { Self.held }
    func begin() -> Bool { Self.held = true; return true }
    func end() -> Bool { Self.held = false; return true }
    func moveNext() -> Bool { true }
    func movePrevious() -> Bool { true }
}
enum HeldButtonEmitter {
    static var held: Set<FixedRemoteButton> = []
    static func post(_ button: FixedRemoteButton, _ edge: HeldButtonEdge) -> Bool {
        if edge.isDown { held.insert(button) } else { held.remove(button) }
        return true
    }
}
enum FixedKeyEmitter {
    static var returns = 0, locks = 0
    static func sendReturn() { returns += 1 }
    static func lockScreen() { locks += 1 }
    static var mediaTaps: [FixedRemoteButton] = []
    static func tapMedia(_ button: FixedRemoteButton) { mediaTaps.append(button) }
}

@MainActor
private func runReplay() {
    let input = RemoteInputHandler()
    let cursor = CursorController()
    let surface = TouchHandler(cursorController: cursor)
    var connected = false, ignored = false, opened = 0, siriCancelled = 0
    var siriServices: [UInt64] = []
    input.onSiriButtonEdge = { down, id in if down { siriServices.append(id) } }
    input.onSiriButtonCancelled = { siriCancelled += 1 }
    input.onPhysicalButtonStateChanged = { surface.physicalButton($0, pressed: $1) }
    input.onPhysicalButtonStateReset = { surface.resetPhysicalButtons() }
    let detector = RemoteDetector(openInterface: input.openRemoteInterface) { event in
        switch event {
        case .added(let id):
            opened += 1
            surface.start(for: id)
        case .removed(let device, _): input.removeRemoteDevice(device)
        case .reset: input.removeAllRemoteDevices()
        }
        connected = event.isConnected
        if !connected { surface.stop() }
    }
    detector.onSecondRemoteIgnoredChanged = { ignored = $0 }

    detector.startDetection()
    check(discoveryCount() == 0, "denied access cannot start discovery")
    grantAccess()
    detector.startDetection()
    reportMatch(buttons)
    detector.stopDetection()
    detector.startDetection()
    reportMatch(keyboard)
    reportMatch(unsupported)
    drain()
    check(usesIndependentDevices() && openAttempts(keyboard) == 0 && openAttempts(buttons) == 0,
          "independent discovery ignores a different product and stale matches")
    check(openAttempts(unsupported) == 1 && !connected, "a failed sibling never claims the remote")
    setInterfacePresent(unsupported, false)
    reportMatch(buttons)
    reportMatch(buttons)
    setInterfacePresent(digitizer, true)
    setInterfacePresent(peerButtons, true)
    drain()
    send([touch(0, MTTouchStateMakeTouch, 0.5, 0.5)]); send([])
    setSelectPressed(buttons, true)
    setSelectPressed(buttons, false)
    drain(0.85)
    check(FixedKeyEmitter.returns == 0 && cursor.clicks == 0, "the suppressed wake press cannot leak a touch click")
    check(opened == 2 && connected && openAttempts(buttons) == 2 && exclusiveAttempts(buttons) == 1,
          "exclusive busy falls back to shared once, duplicate discovery is inert")
    check(openAttempts(digitizer) == 1 && exclusiveAttempts(digitizer) == 0,
          "digitizer is shared from the first attempt")
    check(ignored && openAttempts(peerButtons) == 0 && startCount(0) == 1 && startCount(3) == 0,
          "only the selected A2854 owns buttons and touch")
    setInterfacePresent(peerButtons, false)
    drain()
    check(!ignored, "peer removal clears the secondary-remote status")
    let filter = MediaKeyFilter()
    let nativePlay = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
        data1: (Int(NX_KEYTYPE_PLAY) << 16) | 0xa00, data2: -1)!.cgEvent!
    var suppressedBeforeScan = false
    input.mediaFilter = filter
    input.onButtonActivity = {
        if FixedKeyEmitter.mediaTaps.isEmpty { suppressedBeforeScan = filter.shouldConsume(nativePlay) }
    }
    pressPlayPause()
    input.onButtonActivity = nil
    check(suppressedBeforeScan, "media ownership is visible before a touch rescan")
    check(FixedKeyEmitter.mediaTaps == [.playPause], "a normal media release activates exactly once")

    let center = touch(1, MTTouchStateMakeTouch, 0.5, 0.5)
    send([center])
    ring(1, firstState: MTTouchStateTouching)
    send([])
    drain()
    check(cursor.wheels == 0 && cursor.moves > 0, "continuous centre-to-edge motion remains pointer motion")
    send([center])
    ring(2, firstState: MTTouchStateTouching)
    send([])
    drain()
    check(cursor.wheels > 0 && cursor.clicks == 0, "a new finger after a lost lift immediately scrolls")
    cursor.wheels = 0
    send([touch(3, MTTouchStateTouching, 0.5, 0.5)])
    ring(3)
    send([])
    drain()
    check(cursor.wheels > 0 && cursor.clicks == 0, "MakeTouch with a reused ID starts a new contact")
    let second = touch(4, MTTouchStateTouching, 0.51, 0.51)
    send([center]); send([center, second]); send([second]); send([])
    drain()
    check(cursor.rightClicks == 1 && cursor.clicks == 0, "two fingers lifting separately still right-click once")
    send([center]); send([])
    setSelectPressed(buttons, true)
    setSelectPressed(digitizer, true)
    setSelectPressed(buttons, false)
    setSelectPressed(digitizer, false)
    drain(0.21)
    check(FixedKeyEmitter.returns == 1 && cursor.clicks == 0, "mirrored centre release sends one Return and cancels the queued tap")
    var settings = Config.Settings.default
    settings.touchEnabled = false
    surface.apply(settings)
    cursor.wheels = 0
    send([center]); send([]); ring(5); send([])
    drain()
    check(cursor.wheels > 0 && cursor.clicks == 0, "ring alone works with touch disabled")
    settings.touchEnabled = true
    settings.circularScroll.enabled = false
    surface.apply(settings)
    cursor.wheels = 0
    // An out-and-back flick must never turn into a tap after swipe removal.
    send([center])
    send([touch(center.fingerID, MTTouchStateTouching, 0.95, 0.5)])
    send([touch(center.fingerID, MTTouchStateTouching, 0.5, 0.5)])
    send([])
    drain()
    check(cursor.clicks == 0 && cursor.rightClicks == 1, "a quick reversal does not click")
    ring(6); send([]); send([center]); send([])
    drain()
    check(cursor.wheels == 0 && cursor.clicks == 1, "ordinary tap works with ring disabled")
    surface.apply(.default)
    refreshFirstWrapper()
    surface.tryReconnectTrackpad()
    drain(0.4)
    check(startCount(1) == 0 && stopCount(0) == 0, "a new wrapper for the same service preserves callbacks")
    cursor.wheels = 0
    ring(7)
    replaceFirstService()
    failNextStart()
    surface.tryReconnectTrackpad()
    drain(0.45)
    check(stopCount(0) == 1 && startCount(2) == 2 && cursor.wheels == 0,
          "same-ID service replacement discards queued scroll and retries startup")
    let moves = cursor.moves
    ring(8, from: 0); send([], from: 0)
    drain()
    check(cursor.moves == moves && cursor.wheels == 0, "late callbacks from a retired surface are ignored")
    ring(9, from: 2); send([], from: 2)
    drain()
    check(cursor.wheels > 0, "the new surface scrolls")
    send([center], from: 2); send([], from: 2)
    surface.stop()
    surface.start(for: "serial:test-remote")
    drain()
    check(cursor.clicks == 1, "stop/start with the same handle cancels old queued taps")
    var stale = center
    emitRetiredFrame(2, &stale, 1)
    emitRetiredFrame(2, nil, 0)
    drain()
    check(cursor.clicks == 1, "callbacks from an earlier registration cannot use the same handle")
    send([center], from: 2)
    send([touch(1, MTTouchStateTouching, .nan, 0.5)], from: 2)
    send([], from: 2)
    drain()
    check(cursor.clicks == 1, "a corrupt position cancels the contact")
    for code: UInt32 in [0x41, 0x30, 0xcd, 0xe2, 0x04, 0x60, 0x224] {
        sendButton(buttons, code, true)
    }
    check(siriServices == [702], "voice uses the registry ID of the actual Siri button interface")
    check(AppSwitcherKeyLatch.held && HeldButtonEmitter.held == [.menu], "TV and Delete are held")
    setInterfacePresent(buttons, false)
    drain()
    check(connected && siriCancelled == 1 && !AppSwitcherKeyLatch.held && HeldButtonEmitter.held.isEmpty,
          "removing one interface releases its holds while a sibling remains")
    check(FixedKeyEmitter.returns == 1 && FixedKeyEmitter.locks == 0 && FixedKeyEmitter.mediaTaps == [.playPause],
          "disconnect cannot trigger Return, lock or media actions")
    setInterfacePresent(digitizer, false)
    drain()
    check(!connected, "last removal clears the connection")
    detector.stopDetection()
}

MainActor.assumeIsolated { runReplay() }
