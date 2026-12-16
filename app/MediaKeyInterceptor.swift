import Cocoa
import CoreGraphics
import IOKit.hidsystem

/// Only exchange value snapshots with the tap. No calls back into HID, TCC, UI or
/// VoiceCoordinator on the WindowServer's synchronous event path.
final class MediaKeyFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var buttons = FixedButtonHoldState()
    private var suppression = MediaKeySuppressionPolicy<FixedRemoteButton>()
    private var typelessHeld = false
    private var pendingVolume: VoiceVolumeButton?
    private var retired = false

    func update(_ state: FixedButtonHoldState) {
        lock.withLock { buttons = state }
    }

    func beginTypelessHold() {
        lock.withLock {
            pendingVolume = nil
            typelessHeld = true
        }
    }

    func takeVolume(ending: Bool = false) -> VoiceVolumeButton? {
        lock.withLock {
            if ending { typelessHeld = false }
            defer { pendingVolume = nil }
            return pendingVolume
        }
    }

    func reset(retire: Bool = false) {
        lock.withLock {
            retired = retired || retire
            buttons = FixedButtonHoldState()
            suppression.reset()
            typelessHeld = false
            pendingVolume = nil
        }
    }

    func shouldConsume(_ event: CGEvent, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        // NX_SYSDEFINED includes physical mouse button changes. Avoid even the
        // NSEvent conversion when there is no remote media activity.
        let active = lock.withLock {
            !retired && (typelessHeld || suppression.hasSuppressedKeys
                || buttons.suppressesNativeMedia(.volumeUp, at: now)
                || buttons.suppressesNativeMedia(.volumeDown, at: now)
                || buttons.suppressesNativeMedia(.playPause, at: now)
                || buttons.suppressesNativeMedia(.mute, at: now))
        }
        guard active, let ns = NSEvent(cgEvent: event), ns.type == .systemDefined,
              ns.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return false }
        let state = (ns.data1 >> 8) & 0xff
        guard state == 0x0a || state == 0x0b else { return false }
        let button: FixedRemoteButton
        let volume: VoiceVolumeButton?
        switch Int32((ns.data1 >> 16) & 0xffff) {
        case NX_KEYTYPE_PLAY: button = .playPause; volume = nil
        case NX_KEYTYPE_MUTE: button = .mute; volume = nil
        case NX_KEYTYPE_SOUND_UP: button = .volumeUp; volume = .up
        case NX_KEYTYPE_SOUND_DOWN: button = .volumeDown; volume = .down
        default: return false
        }
        return lock.withLock {
            guard !retired else { return false }
            let chord = typelessHeld
            let duplicate = buttons.suppressesNativeMedia(button, at: now)
            return suppression.shouldSuppress(
                button, isDown: state == 0x0a, isRepeat: ns.data1 & 1 != 0,
                volumeButton: volume,
                handleVoiceChord: { key in
                    if chord { self.pendingVolume = key }
                    return chord
                },
                isDuplicateRemotePress: { duplicate }
            )
        }
    }
}

/// Only the worker services this Mach port. Main can enable or invalidate
/// the port. Hold the filter strongly until the last callback has returned.
private final class MediaTapWorker: @unchecked Sendable {
    let tap: CFMachPort
    let filter: MediaKeyFilter

    init(tap: CFMachPort, filter: MediaKeyFilter) {
        self.tap = tap
        self.filter = filter
    }

    func run() {
        withExtendedLifetime(filter) {
            guard CFMachPortIsValid(tap),
                  let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            else { CFMachPortInvalidate(tap); return }
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .defaultMode)
            while CFMachPortIsValid(tap) {
                autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 1, true) }
            }
            CFRunLoopRemoveSource(loop, source, .defaultMode)
        }
    }
}

@MainActor
final class MediaKeyInterceptor {
    let filter = MediaKeyFilter()
    var onAccessibilityRevoked: (() -> Void)?
    private var eventTap: CFMachPort?
    private var healthTimer: Timer?

    func start() {
        guard healthTimer == nil else { return }
        // SiriRemoteApp tears down the whole pipeline on sleep. Rebuild an
        // invalidated tap at most once per tick without replacing the HID snapshot.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureEnabled() }
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
        ensureEnabled()
    }

    private func ensureEnabled() {
        guard AXIsProcessTrusted() else {
            onAccessibilityRevoked?()
            return
        }
        if let tap = eventTap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let snapshot = filter
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(NX_SYSDEFINEDMASK),
            callback: { _, type, event, refcon in
                guard type.rawValue == NX_SYSDEFINED, let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let filter = Unmanaged<MediaKeyFilter>.fromOpaque(refcon).takeUnretainedValue()
                return filter.shouldConsume(event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(snapshot).toOpaque()
        ) else {
            rmDebug("❌ MediaKeyInterceptor: CGEvent.tapCreate FAILED — check Accessibility permission")
            return
        }
        eventTap = tap
        // The WindowServer waits for a filtering tap. Never service this one on
        // the same run loop as permission dialogs, device discovery or rendering.
        let worker = MediaTapWorker(tap: tap, filter: snapshot)
        let thread = Thread { worker.run() }
        thread.name = "com.deanxi.siriremote.media-event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil
        filter.reset(retire: true)
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
    }

    deinit {
        healthTimer?.invalidate()
        if let eventTap { CFMachPortInvalidate(eventTap) }
    }
}
