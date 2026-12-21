import CoreGraphics
import Foundation
import FreefallCore

/// Listen-only CGEventTap: tells the session when the user touches the mouse
/// or keyboard (stop, NACK) and when Esc is pressed twice (stop everything).
/// It never modifies or blocks events. Events Freefall posts carry
/// `Freefall.eventTag` and are ignored.
public final class UserInputTap {
    public var onDecision: ((InputArbiter.Decision, ObservedInput) -> Void)?
    /// Every Esc the user presses (not ours): stops speech and clears ink.
    public var onEscape: (() -> Void)?
    /// Whether the session is planning or running a command the user can interrupt.
    public var agentBusy: () -> Bool = { false }
    /// Whether the session is paused/yielding and wants deliberate-activity heartbeats.
    public var observingActivity: () -> Bool = { false }
    /// Called for deliberate user activity while `observingActivity()` is true and `agentBusy()` is false.
    public var onUserActivity: ((ObservedInput) -> Void)?
    /// True while Freefall itself is posting synthetic input (or within grace); suppresses untagged `flagsChanged` side-effects.
    /// `ClientSession.start()` wires this to `InjectedInput.shared.posting`.
    public var isSelfPosting: () -> Bool = { false }
    public private(set) var arbiter = InputArbiter()
    public private(set) var error: String?
    let clock: SessionClock
    var tap: CFMachPort?
    var source: CFRunLoopSource?

    public init(clock: SessionClock) { self.clock = clock }

    public static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    /// True when a scrollWheel event represents deliberate scrolling rather than
    /// macOS trackpad momentum inertia, phase-only touch/lift notifications,
    /// zero-delta events, or tiny continuous sub-3pt wobble.
    public static func isActiveScroll(
        momentumPhase: Int64, scrollPhase: Int64, isContinuous: Int64,
        delta1: Int64, delta2: Int64, pointDelta1: Int64, pointDelta2: Int64
    ) -> Bool {
        if momentumPhase != 0 { return false }
        // NSEvent.Phase: ended = 4, cancelled = 8, mayBegin = 128
        if scrollPhase == 4 || scrollPhase == 8 || scrollPhase == 128 { return false }
        if delta1 == 0 && delta2 == 0 && pointDelta1 == 0 && pointDelta2 == 0 { return false }
        if isContinuous != 0 && delta1 == 0 && delta2 == 0 && abs(pointDelta1) < 3 && abs(pointDelta2) < 3 {
            return false
        }
        return true
    }

    /// Reduce a CGEvent to what the arbiter needs. Pure; tests feed synthetic events.
    public static func observe(_ type: CGEventType, _ event: CGEvent, time: Double) -> ObservedInput? {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        let kind: ObservedInput.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .mouseMoved: kind = .mouseMove
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouseDrag
        case .scrollWheel:
            if userData != Freefall.eventTag && !isActiveScroll(
                momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase),
                scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous),
                delta1: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
                delta2: event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
                pointDelta1: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                pointDelta2: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
            ) {
                return nil
            }
            kind = .scroll
        default: return nil
        }
        let isKey = kind == .keyDown || kind == .keyUp || kind == .flagsChanged
        let code = (kind == .keyDown || kind == .keyUp) ? UInt16(event.getIntegerValueField(.keyboardEventKeycode)) : nil
        let p = isKey ? nil : Optional(event.location)
        let flags = kind == .flagsChanged ? Optional(event.flags.rawValue & modifierMask) : nil
        return ObservedInput(kind: kind, keyCode: code, userData: userData, time: time,
                             x: p.map { Double($0.x) }, y: p.map { Double($0.y) }, flags: flags)
    }

    /// The device-independent modifier bits: caps lock, shift, control,
    /// option, command and fn. Side (left/right) and coalescing bits are left
    /// out, so a remapper's virtual keyboard reporting the same modifiers
    /// counts as the same state (#371).
    public static let modifierMask: UInt64 = (CGEventFlags.maskAlphaShift.rawValue | CGEventFlags.maskShift.rawValue
        | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskSecondaryFn.rawValue)

    /// How much pointer motion counts as the user taking over.
    public var tolerance: PointerTolerance = .standard {
        didSet { arbiter.apply(tolerance) }
    }

    /// Feed one event through the arbiter (also used by tests).
    @discardableResult
    public func handle(_ input: ObservedInput) -> InputArbiter.Decision {
        // Suppress untagged macOS/IME modifier side-effects while Freefall is posting.
        // Keys, mouse clicks/moves/scrolls, and Esc are never suppressed.
        if input.kind == .flagsChanged && !input.isOurs && isSelfPosting() { return .ignore }
        if input.kind == .keyDown, input.keyCode == 53, !input.isOurs { onEscape?() }
        let (d, activity) = arbiter.observeEvent(input, agentBusy: agentBusy(), trackActivity: observingActivity())
        if d != .ignore {
            onDecision?(d, input)
        } else if activity {
            onUserActivity?(input)
        }
        return d
    }

    public func resetKillSwitch() { arbiter.killSwitch.reset() }
    public func resetMoves() { arbiter.clearMoves() }

    /// Ensure an installed tap is enabled (macOS may disable a tap after callback timeout).
    @discardableResult
    public func ensureEnabled() -> Bool {
        guard let t = tap else { return false }
        if !CGEvent.tapIsEnabled(tap: t) {
            CGEvent.tapEnable(tap: t, enable: true)
        }
        return CGEvent.tapIsEnabled(tap: t)
    }

    /// Install on the main run loop. Prefers pass-through `.defaultTap` (callback
    /// always returns the event unmodified) because Accessibility authorizes full
    /// keyDown/keyUp observation there, while `.listenOnly` requires Input Monitoring
    /// and may strip keyboard bits or stay disabled. Falls back to `.listenOnly` if
    /// `.defaultTap` cannot be created or enabled.
    @discardableResult
    public func start() -> Bool {
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<UserInputTap>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if let o = UserInputTap.observe(type, event, time: me.clock.now()) {
                me.handle(o)
            }
            return Unmanaged.passUnretained(event)
        }
        var chosen: CFMachPort?
        for opts in [CGEventTapOptions.defaultTap, CGEventTapOptions.listenOnly] {
            guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: opts,
                                            eventsOfInterest: Self.mask, callback: cb, userInfo: ref)
            else { continue }
            CGEvent.tapEnable(tap: t, enable: true)
            if CGEvent.tapIsEnabled(tap: t) {
                chosen = t
                break
            }
            CFMachPortInvalidate(t)
        }
        guard let t = chosen else {
            error = "cannot create the input tap (grant Accessibility or Input Monitoring)"
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    public func stop() {
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            CFMachPortInvalidate(t)
        }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
    }
}
