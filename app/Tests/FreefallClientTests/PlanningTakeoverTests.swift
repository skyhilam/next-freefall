import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct PlanningTakeoverTests {
    @MainActor @Test func stopPendingPlanningBeforeTheFirstCommand() {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg)
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(session.inFlight == nil && session.queue.isEmpty)
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 1)
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 1)
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Paused"]))
        session.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Thinking"]))
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 2)
    }

    @MainActor @Test func takeoverUsesTheExistingInputThresholdAndStopsLateCommands() {
        var config = SessionConfig()
        config.mode = .dryRun
        let s = ClientSession(config: config)
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { s.acceptsTakeover }
        tap.onDecision = { d, _ in s.userInput(d) }
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(s.acceptsTakeover)
        #expect(tap.handle(ObservedInput(kind: .keyDown, userData: Freefall.eventTag, time: 0)) == .ignore)
        for i in 0..<8 {
            tap.handle(ObservedInput(kind: .mouseMove, time: 0.01 * Double(i), x: 12 * Double(i), y: 0))
        }
        #expect(!s.acceptsTakeover && s.connection.sentEvents == 1)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Working"]))
        s.handle(Envelope(type: EventType.commands, ts: 1,
                          data: ["cmds": [["cmd_id": "late", "line": "click 10 10", "mode": "dry-run"]]]))
        #expect(!s.acceptsTakeover && !s.busy && s.queue.isEmpty && s.connection.sentEvents == 1)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Paused"]))
        #expect(!s.acceptsTakeover)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 3, data: ["label": "Working"]))
        #expect(s.acceptsTakeover)
    }

    @MainActor @Test func typingDuringGuideBackgroundOrConfirmationDoesNotCancelTheTask() {
        for mode in InputMode.allCases {
            var config = SessionConfig()
            config.mode = mode
            let s = ClientSession(config: config)
            #expect(!s.acceptsTakeover)
            s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
            #expect(s.acceptsTakeover == (mode == .dryRun || mode == .drive))
            s.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Waiting for you"]))
            #expect(!s.acceptsTakeover)
            s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Listening"]))
            #expect(!s.acceptsTakeover)
        }
    }

    @MainActor @Test func submitGracePreventsImmediateSelfCancelWhileKeepingExecutionTakeoverAndEsc() async throws {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        s.submitTakeoverGraceSeconds = 0.05
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { s.acceptsTakeover }
        tap.onDecision = { d, _ in s.userInput(d) }

        // Inside the submit grace window while only planning, pointer drift does not self-cancel.
        s.sendText("open file", replay: true)
        let afterSend = s.connection.sentEvents
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(!s.acceptsTakeover)
        for i in 0..<8 {
            tap.handle(ObservedInput(kind: .mouseMove, time: 0.01 * Double(i), x: 12 * Double(i), y: 0))
        }
        #expect(s.connection.sentEvents == afterSend)

        // After the grace window expires, planning takeover works normally.
        try await Task.sleep(nanoseconds: 70_000_000)
        #expect(s.acceptsTakeover)
        for i in 0..<8 {
            tap.handle(ObservedInput(kind: .mouseMove, time: 1.0 + 0.01 * Double(i), x: 12 * Double(i), y: 0))
        }
        #expect(s.connection.sentEvents == afterSend + 1)

        // Execution work (commands queued / busy) enables takeover immediately even inside the grace window.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Paused"]))
        s.sendText("open file", replay: true)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 3, data: ["label": "Thinking"]))
        #expect(!s.acceptsTakeover)
        s.handle(Envelope(type: EventType.commands, ts: 3,
                          data: ["cmds": [["cmd_id": "exec1", "line": "click 10 10", "mode": "drive"]]]))
        #expect(s.acceptsTakeover)

        // Esc twice stops immediately even inside the grace window.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 4, data: ["label": "Paused"]))
        s.sendText("open file", replay: true)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 5, data: ["label": "Thinking"]))
        #expect(!s.acceptsTakeover)
        let firstEsc = tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 10.0))
        let secondEsc = tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 10.2))
        #expect(firstEsc == .ignore)
        #expect(secondEsc == .killAll)
        #expect(s.stopped)
    }
}
