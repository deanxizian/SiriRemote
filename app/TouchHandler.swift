//
//  TouchHandler.swift
//  SiriRemote (HyperVibe-derived touch handling)
//
//  Handles Siri Remote trackpad input using Apple's private MultitouchSupport.framework
//

import Foundation
import CoreGraphics
import QuartzCore
import AppKit
import Darwin
import IOKit.hid

// The private framework can finish a callback after unregister, even if the
// next registration reuses the same MTDevice pointer. The opaque context is a
// token, never an unretained Swift object. This App owns one remote at a time.
private final class TouchCallbackRoute: @unchecked Sendable {
    static let shared = TouchCallbackRoute()
    private let lock = NSLock()
    private weak var handler: TouchHandler?
    private var token: UInt = 0

    func register(_ owner: TouchHandler) -> UInt {
        lock.withLock {
            token &+= 1
            if token == 0 { token = 1 }
            handler = owner
            return token
        }
    }

    func resolve(_ value: UInt) -> TouchHandler? {
        lock.withLock { value == token ? handler : nil }
    }

    func unregister(_ value: UInt) {
        lock.withLock { if value == token { handler = nil } }
    }
}

private func touchCallback(device: MTDevice?,
                           touches: UnsafeMutablePointer<MTTouch>?,
                           numTouches: Int,
                           timestamp: Double,
                           frame: Int,
                           refcon: UnsafeMutableRawPointer?) {
    guard let refcon = refcon else { return }
    let token = UInt(bitPattern: refcon)
    TouchCallbackRoute.shared.resolve(token)?.handleTouches(
        device: device, registration: token, touches: touches, count: numTouches
    )
}

class TouchHandler {
    
    /// mach_absolute_time() is in machine-dependent units; convert to seconds via timebase.
    private static let machTimebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t(numer: 0, denom: 0)
        if mach_timebase_info(&info) == 0 {
            return (info.numer, info.denom)
        }
        return (1, 1)
    }()
    
    private static func machDeltaToSeconds(from startMach: UInt64) -> Double {
        guard startMach > 0 else { return 0 }
        let now = mach_absolute_time()
        let delta = now >= startMach ? (now - startMach) : 0
        let nanos = delta * UInt64(Self.machTimebase.numer) / UInt64(Self.machTimebase.denom)
        return Double(nanos) / 1_000_000_000.0
    }
    
    private let cursorController: CursorController
    // Device lifetime is main-thread only. The MT callback and settings share one lock.
    private var selectedRemote: String?
    private var device: MTDevice?
    private var reconnectTimer: Timer?
    private var retry: DispatchWorkItem?
    private let touchStateLock = NSLock()
    private var registration: UInt = 0
    private var activeHandle: ObjectIdentifier?
    private var outputGeneration: UInt64 = 0
    private var lastSingleTouch: (finger: Int32, path: Int32, wasMake: Bool)?
    private var glassButtons: Set<String> = []
    private var guardUntil: TimeInterval = 0

    private var lastTouchPosition: CGPoint?
    private var lastTouchCount = 0
    private var lastTouchTime: UInt64 = 0
    private var touchStartTime: UInt64 = 0
    private var touchStartPosition: CGPoint = .zero
    private var maxTapTravel: CGFloat = 0

    // Read and replace one configuration snapshot under the frame lock.
    private var settings = Config.Settings.default
    private var circularConfig: CircularScrollConfig { settings.circularScroll }

    func apply(_ updated: Config.Settings) {
        touchStateLock.lock()
        defer { touchStateLock.unlock() }
        if settings.touchEnabled != updated.touchEnabled
            || circularConfig.enabled != updated.circularScroll.enabled {
            invalidateContact()
        }
        settings = updated
        circularDetector.update(config: updated.circularScroll)
    }

    func physicalButton(_ name: String, pressed: Bool) {
        guard ["ringUp", "ringDown", "ringLeft", "ringRight", "select"].contains(name) else { return }
        touchStateLock.lock()
        defer { touchStateLock.unlock() }
        if pressed {
            glassButtons.insert(name)
            guardUntil = CACurrentMediaTime() + 0.2
            invalidateContact()
        } else {
            glassButtons.remove(name)
        }
    }

    func resetPhysicalButtons() {
        touchStateLock.lock()
        defer { touchStateLock.unlock() }
        glassButtons.removeAll()
        guardUntil = 0
        invalidateContact()
    }

    private let cursorScale: CGFloat = 500.0
    private var featurePolicy: TouchFeaturePolicy {
        TouchFeaturePolicy(
            touchEnabled: settings.touchEnabled,
            circularScrollEnabled: circularConfig.enabled
        )
    }
    private let circularDetector = CircularScrollDetector(config: .default)
    private var circularActive = false
    // Only contacts that begin on the ring may transition to scrolling.
    private var circularEligible = false
    // Neither a ring scroll nor a two-finger scroll may end as a click.
    private var didScroll = false
    /// Sub-pixel accumulator so smooth continuous rotation emits whole scroll pixels as they add up.
    private var scrollRemainder: Double = 0
    private let pressFreezeWindow = 15
    private var pressFreezeFrames = 0

    private var lastContact: Float = 0
    /// Position-follow smoothing for circular scroll: total scroll always equals total rotation ×
    /// speed (never over/under), and each frame eases toward that target (circularConfig.scrollEase)
    /// so jittery hand circling still scrolls smoothly.
    private var rotationTotal: Double = 0
    private var scrollEmitted: Double = 0
    private let tapMaxDuration: Double = 0.22
    private let tapMaxDistance: CGFloat = 0.07
    private var sessionMaxFingers = 0
    private let reconnectInterval: TimeInterval = 2.0
    private let touchStarvationThreshold: TimeInterval = 15.0

    init(cursorController: CursorController) {
        self.cursorController = cursorController
    }
    
    deinit {
        stop()
    }
    
    @MainActor
    func start(for physicalID: String) {
        guard selectedRemote != physicalID else { return }
        stop()
        selectedRemote = physicalID
        reconcile()
        let rescan: @MainActor @Sendable () -> Void = { [weak self] in
            self?.reconcile(recoverSilent: true)
        }
        let timer = Timer(timeInterval: reconnectInterval, repeats: true) { _ in
            MainActor.assumeIsolated { rescan() }
        }
        reconnectTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        selectedRemote = nil
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        retry?.cancel()
        retry = nil
        detach()
        resetPhysicalButtons()
    }

    /// A wake press can precede the new MT service. Coalesce the delayed rescan.
    func tryReconnectTrackpad() {
        guard selectedRemote != nil, retry == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.retry = nil
            self?.reconcile()
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        reconcile()
    }

    private func deviceID(_ dev: MTDevice) -> UInt64 {
        var value: UInt64 = 0
        MTDeviceGetDeviceID(dev, &value)
        return value
    }

    /// Match the MT service to the selected HID remote. On older frameworks
    /// without identity metadata only accept one unambiguous remote-sized surface.
    private func surface(for physicalID: String, in list: [MTDevice]) -> MTDevice? {
        let candidates = list.filter { dev in
            var w: Int32 = 0, h: Int32 = 0
            return !MTDeviceIsBuiltIn(dev)
                && MTDeviceGetSensorSurfaceDimensions(dev, &w, &h) == 0
                && min(w, h) > 0 && max(w, h) < 6000
        }
        for candidate in candidates {
            let service = SRMTouchService(candidate)
            if service != 0 {
                func property(_ key: CFString) -> Any? {
                    IORegistryEntrySearchCFProperty(service, kIOServicePlane, key, nil,
                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
                }
                let vendor = property(kIOHIDVendorIDKey as CFString) as? Int
                let product = property(kIOHIDProductIDKey as CFString) as? Int
                if let vendor, vendor != 0x004C { continue }
                if let product, product != 0x0315 { continue }
                if let identity = remoteIdentity(property: property),
                   identity.prefix(while: { $0 != ":" }) == physicalID.prefix(while: { $0 != ":" }) {
                    if identity == physicalID { return candidate }
                    continue
                }
                guard vendor == 0x004C, product == 0x0315 else { continue }
            }
            if candidates.count == 1 { return candidate }
        }
        return nil
    }

    private func reconcile(recoverSilent: Bool = false) {
        guard let selectedRemote, let array = MTDeviceCreateList()?.takeRetainedValue() else { return }
        guard let next = surface(for: selectedRemote, in: array as [MTDevice]) else {
            detach()
            return
        }
        if let current = device {
            // Wrappers may change on each scan. Services change on reconnect even
            // when the system reuses the numerical device ID.
            let old = SRMTouchService(current), new = SRMTouchService(next)
            let same = old != 0 && new != 0 ? IOObjectIsEqualTo(old, new) != 0
                : deviceID(current) == deviceID(next)
            touchStateLock.lock()
            let silent = recoverSilent && Self.machDeltaToSeconds(from: lastTouchTime) > touchStarvationThreshold
            touchStateLock.unlock()
            if same && MTDeviceIsRunning(current) && !silent { return }
            detach()
        }
        device = next
        touchStateLock.lock()
        registration = TouchCallbackRoute.shared.register(self)
        activeHandle = ObjectIdentifier(next)
        lastTouchTime = mach_absolute_time()
        touchStateLock.unlock()
        MTRegisterContactFrameCallbackWithRefcon(
            next, touchCallback, UnsafeMutableRawPointer(bitPattern: registration)
        )
        let result = MTDeviceStart(next, 0)
        if result != 0 {
            rmDebug("A2854 touch start failed: \(result)")
            detach()
        }
    }

    private func detach() {
        guard let current = device else { return }
        device = nil
        touchStateLock.lock()
        TouchCallbackRoute.shared.unregister(registration)
        registration = 0
        activeHandle = nil
        invalidateContact()
        touchStateLock.unlock()
        // Never wait for a callback while holding its lock.
        MTUnregisterContactFrameCallback(current, touchCallback)
        MTDeviceStop(current)
        _ = cursorController.cancelSyntheticInput()
    }

    fileprivate func handleTouches(device: MTDevice?, registration: UInt,
                                   touches: UnsafeMutablePointer<MTTouch>?, count: Int) {
        guard let device else { return }
        touchStateLock.lock()
        defer { touchStateLock.unlock() }
        guard registration == self.registration, activeHandle == ObjectIdentifier(device),
              count >= 0 else { return }
        lastTouchTime = mach_absolute_time()
        guard glassButtons.isEmpty, CACurrentMediaTime() >= guardUntil else { return }

        guard count > 0, let touchPtr = touches else {
            endContact()
            return
        }

        // Calculate average position of all active touches
        var avgX: Float = 0
        var avgY: Float = 0
        var activeTouchCount = 0
        var contactSize: Float = 0
        var singleTouch: MTTouch?

        for i in 0..<count {
            let touch = touchPtr[i]

            // Only process active touches
            if touch.state == MTTouchStateTouching || touch.state == MTTouchStateMakeTouch {
                let position = touch.normalizedVector.position
                // A malformed private-framework frame must not reach integer scroll
                // conversion, or turn a partial gesture into a tap.
                guard (-1...2).contains(position.x), (-1...2).contains(position.y),
                      touch.zTotal.isFinite else {
                    resetTouchSessionWithoutAction()
                    return
                }
                avgX += position.x
                avgY += position.y
                contactSize += touch.zTotal
                activeTouchCount += 1
                singleTouch = touch
            }
        }
        
        guard activeTouchCount > 0 else {
            endContact()
            return
        }
        // Missing lifts must not carry over the initial contact radius. A second
        // finger lifting is still part of the original two-finger gesture.
        if activeTouchCount == 1, let touch = singleTouch {
            let make = touch.state == MTTouchStateMakeTouch
            if let prior = lastSingleTouch,
               prior.finger != touch.fingerID || prior.path != touch.pathIndex || (make && !prior.wasMake) {
                resetTouchSessionWithoutAction()
            }
            lastSingleTouch = (touch.fingerID, touch.pathIndex, make)
        } else {
            lastSingleTouch = nil
        }
        sessionMaxFingers = max(sessionMaxFingers, activeTouchCount)

        avgX /= Float(activeTouchCount)
        avgY /= Float(activeTouchCount)
        
        let currentPos = CGPoint(x: CGFloat(avgX), y: CGFloat(avgY))
        
        // Handle touch start
        if lastTouchPosition == nil {
            circularActive = false
            didScroll = false
            scrollRemainder = 0
            rotationTotal = 0
            scrollEmitted = 0
            lastContact = contactSize
            pressFreezeFrames = 0
            // Where the finger landed decides what this contact is for. Same radius that defines
            // the ring, so "landed on the ring" and "is on the ring" cannot disagree.
            let landing = hypot(Double(currentPos.x) - 0.5, Double(currentPos.y) - 0.5)
            circularEligible = featurePolicy.permits(.circularScroll)
                && landing >= circularConfig.minRadius
            circularDetector.reset()
            cursorController.resetMoveAccumulator()
            sessionMaxFingers = activeTouchCount
            touchStartTime = mach_absolute_time()
            touchStartPosition = currentPos
            lastTouchPosition = currentPos
            lastTouchCount = activeTouchCount
            return
        }
        
        // A fast circle can finish close to the initial point. The entire path
        // must stay inside the tap tolerance, even when ring scrolling is off.
        maxTapTravel = max(maxTapTravel, hypot(currentPos.x - touchStartPosition.x,
                                               currentPos.y - touchStartPosition.y))

        // Calculate delta
        let deltaX = currentPos.x - (lastTouchPosition?.x ?? currentPos.x)
        let deltaY = currentPos.y - (lastTouchPosition?.y ?? currentPos.y)

        // Process based on finger count: 1 finger = cursor, 2 fingers = scroll
        if activeTouchCount == 1 && lastTouchCount == 1 {
            // Circular scroll (outer ring) preempts the cursor once rotation passes threshold.
            if featurePolicy.permits(.circularScroll) && circularEligible {
                let radians = circularDetector.feed(x: Double(currentPos.x), y: Double(currentPos.y))
                if radians != 0 { circularActive = true; didScroll = true }
                if circularActive {
                    // Apply acceleration to the increment before easing toward the target.
                    let gain = acceleration(abs(radians), low: circularConfig.accelLowSpeed,
                                            high: circularConfig.accelHighSpeed,
                                            curve: circularConfig.accelCurve,
                                            minimum: circularConfig.accelMin,
                                            maximum: circularConfig.accelMax)
                    rotationTotal += radians * gain
                    let target = rotationTotal * circularConfig.pixelsPerRadian
                    let step = (target - scrollEmitted) * circularConfig.scrollEase
                    scrollEmitted += step
                    emitCircularScroll(pixels: step)
                    lastTouchPosition = currentPos
                    lastTouchCount = activeTouchCount
                    return
                }
            }
            // Circular input above intentionally survives while ordinary touch is disabled.
            guard featurePolicy.permits(.pointerOrGesture) else {
                lastContact = contactSize
                lastTouchPosition = currentPos
                lastTouchCount = activeTouchCount
                return
            }
            // Press-to-click freeze: pressing to click spikes contact (zTotal) upward. A sharp
            // per-frame rise = a press starting → freeze the cursor for a short window covering the
            // press + click + release. Also freeze while the physical click is held. Re-anchor so
            // it resumes cleanly.
            let rise = contactSize - lastContact
            lastContact = contactSize
            let speed = Double(hypot(deltaX, deltaY))
            let fingerStill = speed < settings.pressMoveMax
            // A single-frame spike with a still finger distinguishes a press from a slide.
            if Double(rise) > settings.clickRiseThreshold && fingerStill {
                pressFreezeFrames = pressFreezeWindow
            }
            // Freeze during the physical click, or during a press-onset window — but only while the
            // finger stays still. Clear finger movement cancels a stray freeze immediately, so the
            // cursor never feels stuck.
            if cursorController.isClickActive || (pressFreezeFrames > 0 && fingerStill) {
                if pressFreezeFrames > 0 { pressFreezeFrames -= 1 }
                lastTouchPosition = currentPos
                lastTouchCount = activeTouchCount
                return
            }
            pressFreezeFrames = 0

            // Jitter deadzone: ignore sub-threshold frames and keep the anchor so slow
            // deliberate motion still accumulates across frames, but tremor nets ~zero.
            if speed < settings.cursorDeadzone {
                lastTouchCount = activeTouchCount
                return
            }
            moveCursor(deltaX: deltaX, deltaY: deltaY, speed: speed)
            lastTouchPosition = currentPos
        } else if activeTouchCount == 2 && lastTouchCount == 2 {
            if featurePolicy.permits(.pointerOrGesture) {
                performScroll(deltaX: deltaX, deltaY: deltaY)
                if hypot(deltaX, deltaY) > 0.004 { didScroll = true }
            }
            lastTouchPosition = currentPos
        } else {
            lastTouchPosition = currentPos
        }
        
        lastTouchCount = activeTouchCount
    }

    private func endContact() {
        guard let last = lastTouchPosition else { return }
        defer { resetTouchSessionWithoutAction() }
        guard !didScroll, featurePolicy.permits(.pointerOrGesture),
              !cursorController.isClickActive,
              Self.machDeltaToSeconds(from: touchStartTime) < tapMaxDuration else { return }
        if sessionMaxFingers >= 2 {
            let distance = hypot(last.x - touchStartPosition.x, last.y - touchStartPosition.y)
            if distance < tapMaxDistance { enqueue { $0.cursorController.performRightClick() } }
        } else if maxTapTravel < tapMaxDistance {
            enqueue { $0.cursorController.performClick() }
        }
    }

    private func invalidateContact() {
        outputGeneration &+= 1
        resetTouchSessionWithoutAction()
    }

    /// Drop an interrupted device's partial gesture without manufacturing a click.
    /// Caller owns `touchStateLock`.
    private func resetTouchSessionWithoutAction() {
        lastSingleTouch = nil
        lastTouchPosition = nil
        lastTouchCount = 0
        lastContact = 0
        touchStartTime = 0
        touchStartPosition = .zero
        maxTapTravel = 0
        sessionMaxFingers = 0
        circularActive = false
        circularEligible = false
        didScroll = false
        scrollRemainder = 0
        rotationTotal = 0
        scrollEmitted = 0
        pressFreezeFrames = 0
        circularDetector.reset()
        cursorController.resetMoveAccumulator()
    }
    
    /// Caller holds the frame lock. Discard queued output from a retired surface,
    /// including rapid stop/restart, physical click or feature switch changes.
    private func enqueue(_ send: @escaping @Sendable (TouchHandler) -> Void) {
        let token = registration
        let generation = outputGeneration
        DispatchQueue.main.async {
            guard let handler = TouchCallbackRoute.shared.resolve(token) else { return }
            let valid = handler.touchStateLock.withLock { handler.outputGeneration == generation }
            if valid { send(handler) }
        }
    }

    // Pointer motion and the ring use the same smoothstep curve with different units.
    private func acceleration(_ speed: Double, low: Double, high: Double, curve: Double,
                              minimum: Double, maximum: Double) -> Double {
        guard high > low else { return speed < low ? minimum : maximum }
        let t = min(max((speed - low) / (high - low), 0), 1)
        let smooth = t * t * (3 - 2 * t)
        let gain = curve == 1 || smooth == 0 ? smooth : pow(smooth, curve)
        return minimum + (maximum - minimum) * gain
    }

    private func moveCursor(deltaX: CGFloat, deltaY: CGFloat, speed: Double) {
        let gain = acceleration(speed, low: settings.accelLowSpeed, high: settings.accelHighSpeed,
                                curve: settings.accelCurve, minimum: settings.accelMin,
                                maximum: settings.accelMax)
        let effectiveSpeed = CGFloat(settings.cursorSpeed * gain)
        cursorController.moveCursor(deltaX: deltaX * cursorScale * effectiveSpeed,
                                    deltaY: -deltaY * cursorScale * effectiveSpeed)
    }
    /// Emit smooth circular scroll: carry the sub-pixel remainder so a steady rotation scrolls
    /// evenly instead of stepping between whole pixels.
    private func emitCircularScroll(pixels: Double) {
        scrollRemainder += pixels
        let whole = scrollRemainder.rounded(.towardZero)
        guard whole != 0 else { return }
        scrollRemainder -= whole
        let delta = Int32(whole)
        enqueue { $0.cursorController.scroll(deltaX: 0, deltaY: delta) }
    }

    private func performScroll(deltaX: CGFloat, deltaY: CGFloat) {
        let scrollScale = CGFloat(max(80, min(700, circularConfig.pixelsPerRadian * 4)))
        let scrollX = Int32(-deltaX * scrollScale)
        let scrollY = Int32(deltaY * scrollScale)
        
        enqueue { $0.cursorController.scroll(deltaX: scrollX, deltaY: scrollY) }
    }
}
