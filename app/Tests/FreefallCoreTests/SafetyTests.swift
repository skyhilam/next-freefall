import Foundation
import Testing
@testable import FreefallCore

@Suite struct SafetyTests {
    @Test func sessionClockPlacesHostTimesOnItsOwnClock() throws {
        // ScreenCaptureKit's displayTime is in host ticks; the brain compares
        // it with a command's `at`, which is this clock.
        let start = DispatchTime.now().uptimeNanoseconds
        let clock = SessionClock(startNanos: start)
        #expect(clock.at(uptimeNanos: start + 1_500_000_000) == 1.5)
        #expect(clock.at(uptimeNanos: start - 1) == nil)
        let before = clock.now()
        let captured = try #require(clock.at(hostTicks: mach_absolute_time()))
        let after = clock.now()
        #expect(captured >= before - 0.001 && captured <= after + 0.001)
    }

    @Test func escapeTwiceWithinOneSecond() {
        var k = KillSwitch()
        let first = k.onEscape(at: 1.0)
        let second = k.onEscape(at: 1.8)
        #expect(!first)
        #expect(second)
        #expect(k.stopped)
        var k2 = KillSwitch()
        let a = k2.onEscape(at: 1.0)
        let b = k2.onEscape(at: 2.5)
        #expect(!a && !b)
        #expect(!k2.stopped)
    }

    /// Feed a sequence of inputs, return the decisions.
    func run(_ a: inout InputArbiter, _ events: [(ObservedInput, Bool)]) -> [InputArbiter.Decision] {
        events.map { a.observe($0.0, agentBusy: $0.1) }
    }

    @Test func arbiterIgnoresOwnTaggedEvents() {
        var a = InputArbiter()
        let d = run(&a, [(ObservedInput(kind: .mouseDown, userData: Freefall.eventTag, time: 1), true)])
        #expect(d == [.ignore])
        #expect(a.lastUserInput == nil)
    }

    @Test func arbiterInterruptsOnUserInputOnlyWhenBusy() {
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .keyDown, keyCode: 0, time: 1), false),
            (ObservedInput(kind: .keyDown, keyCode: 0, time: 2), true),
            (ObservedInput(kind: .mouseDown, time: 3), true),
            (ObservedInput(kind: .scroll, time: 4), true),
            (ObservedInput(kind: .keyUp, keyCode: 0, time: 5), true),
        ])
        #expect(d == [.ignore, .interrupt, .interrupt, .interrupt, .ignore])
        #expect(a.idleFor(now: 6) == 1)
    }

    // Karabiner-Elements posts untagged flagsChanged events that repeat the
    // current modifier state when the frontmost app changes (#371).
    @Test func flagsChangedWithoutAStateChangeDoesNotInterrupt() {
        let shift: UInt64 = 0x20000
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .flagsChanged, time: 1, flags: 0), true),
            (ObservedInput(kind: .flagsChanged, time: 1.1, flags: 0), true),
            (ObservedInput(kind: .flagsChanged, time: 2, flags: shift), false),
            (ObservedInput(kind: .flagsChanged, time: 3, flags: shift), true),
        ])
        #expect(d == [.ignore, .ignore, .ignore, .ignore])
        #expect(a.idleFor(now: 3) == 1)
        // A real key still takes over after the noise.
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 0, time: 4), agentBusy: true) == .interrupt)
    }

    @Test func realModifierPressOrReleaseStillTakesOver() {
        let shift: UInt64 = 0x20000, command: UInt64 = 0x100000
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .flagsChanged, time: 1, flags: shift), true),          // press shift
            (ObservedInput(kind: .flagsChanged, time: 2, flags: shift | command), true), // add command while holding shift
            (ObservedInput(kind: .flagsChanged, time: 3, flags: shift), true),          // release command
            (ObservedInput(kind: .flagsChanged, time: 4, flags: 0), true),              // release shift
        ])
        #expect(d == [.interrupt, .interrupt, .interrupt, .interrupt])
    }

    @Test func modifierHeldBeforeTheRunThenReleasedTakesOver() {
        let option: UInt64 = 0x80000
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1, flags: option), agentBusy: false) == .ignore)
        // A remapper repeating the held state mid-run is not a takeover.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 2, flags: option), agentBusy: true) == .ignore)
        // Letting go of the key is.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 3, flags: 0), agentBusy: true) == .interrupt)
    }

    @Test func ownTaggedModifierEventsDoNotMoveTheKnownState() {
        let command: UInt64 = 0x100000
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, userData: Freefall.eventTag, time: 1, flags: command), agentBusy: true) == .ignore)
        #expect(a.lastFlags == 0)
        // An untagged event that repeats the state before ours is still no change.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 2, flags: 0), agentBusy: true) == .ignore)
        // The user pressing command is a change.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 3, flags: command), agentBusy: true) == .interrupt)
    }

    @Test func flagsChangedWithoutKnownStateStillInterrupts() {
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1), agentBusy: true) == .interrupt)
    }

    @Test func smallMouseJitterDoesNotInterrupt() {
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .mouseMove, time: 1.0), true),
            (ObservedInput(kind: .mouseMove, time: 1.5), true),
            (ObservedInput(kind: .mouseMove, time: 1.55), true),
            (ObservedInput(kind: .mouseMove, time: 1.6), true),
        ])
        #expect(d == [.ignore, .ignore, .ignore, .interrupt])
    }

    @Test func escapeTwiceKillsEvenWhenIdle() {
        var a = InputArbiter()
        let esc = Keys.escapeKeyCode
        let d = run(&a, [
            (ObservedInput(kind: .keyDown, keyCode: esc, time: 1.0), false),
            (ObservedInput(kind: .keyDown, keyCode: esc, time: 1.4), false),
        ])
        #expect(d == [.ignore, .killAll])
    }

    @Test func staleTargets() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0.0, changedRect: nil)
        h.record(seq: 2, ts: 1.0, changedRect: [0, 0, 100, 100])
        // young command: never stale
        #expect(!h.isStale(seq: 1, now: 1.0))
        // old, and the screen changed since: stale
        #expect(h.isStale(seq: 1, now: 2.0))
        // old, but the change is far from the target: still fresh
        #expect(!h.isStale(seq: 1, now: 2.0, point: (900, 700)))
        #expect(h.isStale(seq: 1, now: 2.0, point: (120, 120)))
        // newest frame, nothing changed since
        #expect(!h.isStale(seq: 2, now: 9.0))
        // unknown seq or none: keep
        #expect(!h.isStale(seq: 99, now: 9.0))
        #expect(!h.isStale(seq: nil, now: 9.0))
    }

    @Test func heartbeatsNeverMakeACommandStale() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0.0, changedRect: [0, 0, 872, 576])
        h.record(seq: 2, ts: 1.0, changedRect: [])  // heartbeat: same picture
        h.record(seq: 3, ts: 2.0, changedRect: [])
        #expect(!h.isStale(seq: 1, now: 3.0, point: (100, 100)))
        h.record(seq: 4, ts: 2.5, changedRect: nil)  // unknown region still counts
        #expect(h.isStale(seq: 1, now: 3.0, point: (100, 100)))
    }

    @Test func localGridIgnoresOppositeCornerChangesButCatchesTargetAndStructuralChanges() {
        let cols = 32, rows = 24
        var g0 = [UInt8](repeating: 240, count: cols * rows)
        var gOpposite = g0
        // Simulate top-right Popover close + bottom-left blinking cursor creating a full-screen changedRect.
        gOpposite[0 * cols + (cols - 1)] = 40
        gOpposite[(rows - 1) * cols + 0] = 40

        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0.0, changedRect: nil, display: 1, size: (1280, 960),
                 grid: g0, gridCols: cols, gridRows: rows)
        h.record(seq: 2, ts: 0.5, changedRect: [0, 0, 1280, 960], display: 1, size: (1280, 960),
                 grid: gOpposite, gridCols: cols, gridRows: rows)
        #expect(!h.isStale(seq: 1, now: 2.0, point: (600, 400)))

        // Genuine local UI change around (600, 400) past staleMs -> stale.
        var gLocal = gOpposite
        for r in 9...11 {
            for c in 14...16 {
                gLocal[r * cols + c] = 20
            }
        }
        h.record(seq: 3, ts: 0.8, changedRect: [520, 320, 160, 160], display: 1, size: (1280, 960),
                 grid: gLocal, gridCols: cols, gridRows: rows)
        #expect(h.isStale(seq: 1, now: 2.0, point: (600, 400)))

        // Structural display/size change -> immediately stale even inside staleMs.
        h.record(seq: 4, ts: 0.9, changedRect: [], display: 2, size: (1280, 960),
                 grid: g0, gridCols: cols, gridRows: rows)
        #expect(h.isStale(seq: 1, now: 1.0, point: (600, 400)))
    }

    @Test func observeEventTracksOnlyDeliberateActivityWhileYielding() {
        let shift: UInt64 = 0x20000
        var a = InputArbiter(tolerance: .assistive)
        // Self-tagged, keyUp, mouseUp, unchanged flagsChanged, and sub-48pt drift are not activity.
        #expect(a.observeEvent(ObservedInput(kind: .keyDown, keyCode: 0, userData: Freefall.eventTag, time: 1.0),
                               agentBusy: false, trackActivity: true) == (.ignore, false))
        #expect(a.observeEvent(ObservedInput(kind: .keyUp, keyCode: 0, time: 1.1),
                               agentBusy: false, trackActivity: true) == (.ignore, false))
        #expect(a.observeEvent(ObservedInput(kind: .mouseUp, time: 1.2),
                               agentBusy: false, trackActivity: true) == (.ignore, false))
        #expect(a.observeEvent(ObservedInput(kind: .flagsChanged, time: 1.3, flags: 0),
                               agentBusy: false, trackActivity: true) == (.ignore, false))
        for i in 0..<5 {
            let r = a.observeEvent(ObservedInput(kind: .mouseMove, time: 1.4 + Double(i) * 0.03,
                                                 x: 100 + Double(i) * 6, y: 100),
                                   agentBusy: false, trackActivity: true)
            #expect(r == (.ignore, false))
        }

        // Deliberate key, click, scroll, drag, changed modifier, and >=48pt move count as activity.
        #expect(a.observeEvent(ObservedInput(kind: .keyDown, keyCode: 0, time: 2.0),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        #expect(a.observeEvent(ObservedInput(kind: .mouseDown, time: 2.1),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        #expect(a.observeEvent(ObservedInput(kind: .scroll, time: 2.2),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        #expect(a.observeEvent(ObservedInput(kind: .mouseDrag, time: 2.3),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        #expect(a.observeEvent(ObservedInput(kind: .flagsChanged, time: 2.4, flags: shift),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        var moveSeen = false
        for i in 0..<4 {
            let r = a.observeEvent(ObservedInput(kind: .mouseMove, time: 3.0 + Double(i) * 0.05,
                                                 x: 100 + Double(i) * 20, y: 100),
                                   agentBusy: false, trackActivity: true)
            #expect(r.decision == .ignore)
            if r.activity { moveSeen = true }
        }
        #expect(moveSeen)

        // Double-Esc still kills everything immediately while observing activity.
        let esc = Keys.escapeKeyCode
        #expect(a.observeEvent(ObservedInput(kind: .keyDown, keyCode: esc, time: 4.0),
                               agentBusy: false, trackActivity: true) == (.ignore, true))
        #expect(a.observeEvent(ObservedInput(kind: .keyDown, keyCode: esc, time: 4.2),
                               agentBusy: false, trackActivity: true) == (.killAll, true))
    }
}
