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

    @MainActor @Test func resumeInputSendTextAndEndAudioClearTakeoverPending() async throws {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        s.submitTakeoverGraceSeconds = 0.05
        var handled: [String] = []
        s.events.commandDone = { c, _ in handled.append(c.cmd_id) }
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { s.acceptsTakeover }
        tap.onDecision = { d, _ in s.userInput(d) }

        // A takeover sets takeoverPending so stale commands are dropped.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        s.userInput(.interrupt)
        #expect(!s.acceptsTakeover)

        // Calling sendText (without waiting for Paused) clears takeoverPending so new commands run.
        s.sendText("type hello", replay: true)
        s.handle(Envelope(type: EventType.commands, ts: 1,
                          data: ["cmds": [["cmd_id": "new1", "line": "type \"hello\"", "mode": "dry-run"]]]))
        #expect(s.busy || s.inFlight != nil || !s.queue.isEmpty || handled.contains("new1"))

        // Wait briefly for the dry-run command to finish cleanly before checking endAudio.
        try await Task.sleep(nanoseconds: 20_000_000)

        // Reset via takeover, then verify endAudio clears takeoverPending and enables submit grace
        // while still honoring double-Esc killAll.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Thinking"]))
        s.userInput(.interrupt)
        #expect(!s.acceptsTakeover)
        let afterNack = s.connection.sentEvents
        s.endAudio()
        #expect(s.connection.sentEvents == afterNack + 1)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 3, data: ["label": "Thinking"]))
        #expect(!s.acceptsTakeover)
        // Double-Esc still kills immediately during the submit grace window.
        let esc1 = tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 20.0))
        let esc2 = tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 20.2))
        #expect(esc1 == .ignore && esc2 == .killAll && s.stopped)

        // Wait for grace window to confirm clean expiry on resumed session.
        s.resumeInput()
        try await Task.sleep(nanoseconds: 70_000_000)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 4, data: ["label": "Thinking"]))
        #expect(s.acceptsTakeover)
    }

    @MainActor @Test func stoppedSessionDropsLateCommandsAndConfirmRequestsAndDismissesActiveConfirm() async throws {
        // Test userStop(), stopAll(), and userInput(.killAll).
        let stopPaths: [(String, (ClientSession) -> Void)] = [
            ("userStop", { $0.userStop() }),
            ("stopAll", { $0.stopAll() }),
            ("killAll", { $0.userInput(.killAll) }),
        ]

        for (name, stop) in stopPaths {
            var cfg = SessionConfig()
            cfg.mode = .dryRun
            cfg.captureEnabled = false
            let overlay = OverlayController()
            let s = ClientSession(config: cfg, overlay: overlay)
            var confirms: [(String, Bool)] = []
            overlay.model.onConfirm = { confirms.append(($0, $1)) }
            var ran: [String] = []
            s.events.commandDone = { c, _ in ran.append(c.cmd_id) }

            s.handle(Envelope(type: EventType.confirmRequest, ts: 0,
                              data: ["confirm_id": "k1", "cmd_id": "c1", "summary": "click 10 10", "countdown_s": 10]))
            #expect(overlay.model.confirm != nil, "\(name): active confirm before stop")

            stop(s)
            #expect(s.stopped, "\(name)")
            #expect(overlay.model.confirm == nil, "\(name): confirm dismissed")
            #expect(confirms.count == 1 && confirms[0].0 == "k1" && confirms[0].1 == false, "\(name): approved false once")
            #expect(overlay.model.state == .paused && overlay.model.labelText == "Stopped", "\(name): paused UI")

            // Late commands and confirm requests while stopped must be ignored.
            s.handle(Envelope(type: EventType.commands, ts: 1,
                              data: ["cmds": [["cmd_id": "late1", "line": "type \"late\"", "mode": "dry-run"]]]))
            s.handle(Envelope(type: EventType.confirmRequest, ts: 1,
                              data: ["confirm_id": "k2", "cmd_id": "c2", "summary": "delete file", "countdown_s": 10]))
            try await Task.sleep(nanoseconds: 25_000_000)
            #expect(ran.isEmpty && s.inFlight == nil && s.queue.isEmpty, "\(name): late command ignored")
            #expect(overlay.model.confirm == nil && confirms.count == 1, "\(name): late confirm ignored")

            // New request after resumeInput()/sendText() accepts commands again.
            s.sendText("new task", replay: true)
            #expect(!s.stopped, "\(name): resumed")
            s.handle(Envelope(type: EventType.commands, ts: 2,
                              data: ["cmds": [["cmd_id": "fresh1", "line": "wait 10", "mode": "dry-run"]]]))
            try await Task.sleep(nanoseconds: 40_000_000)
            #expect(ran == ["fresh1"], "\(name): resumed command ran")
        }

        // Pure predicate checks for post-command focus refresh.
        #expect(ClientSession.shouldRefreshStateAfterCommand(queueEmpty: true, mayTalk: true, stopped: false, captureEnabled: true))
        #expect(!ClientSession.shouldRefreshStateAfterCommand(queueEmpty: false, mayTalk: true, stopped: false, captureEnabled: true))
        #expect(!ClientSession.shouldRefreshStateAfterCommand(queueEmpty: true, mayTalk: false, stopped: false, captureEnabled: true))
        #expect(!ClientSession.shouldRefreshStateAfterCommand(queueEmpty: true, mayTalk: true, stopped: true, captureEnabled: true))
        #expect(!ClientSession.shouldRefreshStateAfterCommand(queueEmpty: true, mayTalk: true, stopped: false, captureEnabled: false))
    }

    @MainActor @Test func sendTextPublishesFreshFrontmostStateBeforeInputAndClearsStaleFocusOnAppSwitch() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s1"]))
        s.publishStateBeforeSubmit = true
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        var stoppedCount = 0
        s.events.stopped = { stoppedCount += 1 }

        var front: (name: String?, bundle: String?, pid: pid_t?) = ("Freefall", "ai.freefall.app", 100)
        s.frontmostApp = { front }
        s.lastFocus = (role: "AXTextField", title: "Command box", context: "")
        s.lastFocusPID = 100
        s.lastFocusAfter = "c1"
        s.publishState(force: true)

        guard let firstState = sent.last, firstState.type == EventType.clientState,
              let s1 = try? firstState.payload(ClientState.self) else {
            Issue.record("expected initial Freefall client.state")
            return
        }
        #expect(s1.frontmost_app == "Freefall")
        #expect(s1.ax_focus?.title == "Command box")

        // Switch frontmost app to TextEdit (different PID), then submit text.
        sent.removeAll()
        front = ("TextEdit", "com.apple.TextEdit", 200)
        s.sendText("FREEFALL CHECK", replay: true)

        #expect(sent.count >= 2)
        #expect(sent[0].type == EventType.clientState)
        #expect(sent[1].type == EventType.inputTextAppend)
        let s2 = try? sent[0].payload(ClientState.self)
        #expect(s2?.frontmost_app == "TextEdit")
        #expect(s2?.ax_focus == nil)

        // Verify events.stopped fires on userStop, stopAll, and killAll.
        s.userStop()
        #expect(stoppedCount == 1)
        s.resumeInput()
        s.stopAll()
        #expect(stoppedCount == 2)
        s.resumeInput()
        s.userInput(.killAll)
        #expect(stoppedCount == 3)
    }

    @MainActor @Test func scrollNoiseFilterAndSelfPostingFlagsSuppression() {
        // Momentum, ended/cancelled/mayBegin phases, zero-delta, and sub-3pt continuous wobble are ignored.
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 1, scrollPhase: 0, isContinuous: 1, delta1: 5, delta2: 0, pointDelta1: 12, pointDelta2: 0))
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 4, isContinuous: 1, delta1: 2, delta2: 0, pointDelta1: 6, pointDelta2: 0))
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 8, isContinuous: 1, delta1: 2, delta2: 0, pointDelta1: 6, pointDelta2: 0))
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 128, isContinuous: 1, delta1: 1, delta2: 0, pointDelta1: 4, pointDelta2: 0))
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 2, isContinuous: 1, delta1: 0, delta2: 0, pointDelta1: 0, pointDelta2: 0))
        #expect(!UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 2, isContinuous: 1, delta1: 0, delta2: 0, pointDelta1: 2, pointDelta2: -2))
        // Deliberate continuous trackpad scroll and discrete mouse wheel still pass through.
        #expect(UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 2, isContinuous: 1, delta1: 0, delta2: 0, pointDelta1: 3, pointDelta2: 0))
        #expect(UserInputTap.isActiveScroll(momentumPhase: 0, scrollPhase: 0, isContinuous: 0, delta1: 1, delta2: 0, pointDelta1: 0, pointDelta2: 0))

        // While Freefall itself is posting, untagged flagsChanged side-effects are ignored,
        // while real keys, clicks, scrolls, and double-Esc are never suppressed.
        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        var posting = true
        tap.isSelfPosting = { posting }
        var decisions: [InputArbiter.Decision] = []
        tap.onDecision = { d, _ in decisions.append(d) }

        #expect(tap.handle(ObservedInput(kind: .flagsChanged, time: 1.0, flags: 0x100000)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 0, time: 1.1)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .mouseDown, time: 1.2)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .scroll, time: 1.3)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: Keys.escapeKeyCode, time: 2.0)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: Keys.escapeKeyCode, time: 2.2)) == .killAll)

        posting = false
        #expect(tap.handle(ObservedInput(kind: .flagsChanged, time: 3.0, flags: 0x20000)) == .interrupt)
        #expect(decisions == [.interrupt, .interrupt, .interrupt, .interrupt, .killAll, .interrupt])
    }

    @MainActor @Test func softYieldLifecycleHeartbeatsResumeAndHardStops() async throws {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        cfg.pointerTolerance = .assistive
        let overlay = OverlayController()
        let s = ClientSession(config: cfg, overlay: overlay)
        #expect(s.capabilities.contains("takeover.resume"))
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s1"]))
        s.publishStateBeforeSubmit = true
        s.yieldHeartbeatInterval = 0.03
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        var front: (name: String?, bundle: String?, pid: pid_t?) = ("TextEdit", "com.apple.TextEdit", 200)
        s.frontmostApp = { front }

        let tap = UserInputTap(clock: s.clock)
        tap.tolerance = cfg.takeoverTolerance
        tap.isSelfPosting = { false }
        tap.agentBusy = { s.acceptsTakeover }
        tap.observingActivity = { s.yieldActive && !s.stopped }
        tap.onDecision = { d, input in s.userInput(d, from: input) }
        tap.onUserActivity = { input in s.noteYieldActivity(input) }

        // Hold shift and enter Thinking, then trigger keyboard interrupt.
        _ = s.executor.held.keys
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(s.acceptsTakeover)
        sent.removeAll()
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 0, time: 1.0)) == .interrupt)
        #expect(s.yieldActive && !s.yieldAcknowledged && !s.acceptsTakeover)
        #expect(sent.compactMap { try? $0.payload(InputNack.self) }.first?.scope == .keyboard)

        // Late pre-yield Working label & command must NOT clear takeoverPending or yieldActive.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0.1, data: ["label": "Working"]))
        s.handle(Envelope(type: EventType.commands, ts: 0.1,
                          data: ["cmds": [["cmd_id": "late", "line": "click 10 10", "mode": "drive"]]]))
        #expect(s.yieldActive && !s.yieldAcknowledged && !s.acceptsTakeover && s.queue.isEmpty)

        // Waiting for you acknowledges the yield, renders detail on pill, and publishes fresh client.state.
        sent.removeAll()
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0.2,
                          data: ["label": "Waiting for you", "detail": "Paused · resumes when idle"]))
        #expect(s.yieldActive && s.yieldAcknowledged && !s.acceptsTakeover)
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.labelText == "Paused · resumes when idle")
        #expect(sent.contains { $0.type == EventType.clientState })

        // Self-tagged events and minor sub-48pt drift do NOT emit heartbeat NACKs.
        sent.removeAll()
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 0, userData: Freefall.eventTag, time: 1.1)) == .ignore)
        for i in 0..<6 {
            #expect(tap.handle(ObservedInput(kind: .mouseMove, time: 1.2 + Double(i) * 0.02, x: 100 + Double(i) * 5, y: 100)) == .ignore)
        }
        #expect(sent.filter { $0.type == EventType.inputNack }.isEmpty)

        // Immediate activity inside heartbeat interval is throttled; after interval it sends one heartbeat NACK.
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 1, time: 1.4)) == .ignore)
        #expect(sent.filter { $0.type == EventType.inputNack }.isEmpty)
        try await Task.sleep(nanoseconds: 45_000_000)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 2, time: 1.5)) == .ignore)
        let beats = sent.filter { $0.type == EventType.inputNack }.compactMap { try? $0.payload(InputNack.self) }
        #expect(beats == [InputNack(scope: .keyboard, cmdIDs: [], released: [])])

        // Resuming Thinking unlocks takeoverPending, resets moves, publishes fresh state, and accepts new commands.
        sent.removeAll()
        var ran: [String] = []
        s.events.commandDone = { c, _ in ran.append(c.cmd_id) }
        front = ("TextEdit", "com.apple.TextEdit", 200)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0.5, data: ["label": "Thinking", "detail": "Resuming"]))
        #expect(!s.yieldActive && !s.yieldAcknowledged && s.acceptsTakeover)
        #expect(sent.contains { $0.type == EventType.clientState })
        s.handle(Envelope(type: EventType.commands, ts: 0.6,
                          data: ["cmds": [["cmd_id": "resume1", "line": "wait 10", "mode": "dry-run"]]]))
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(ran == ["resume1"])

        // Explicit userStop during yieldActive permanently stops; late Thinking cannot unlock.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 1.0, data: ["label": "Thinking"]))
        s.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 2.0))
        #expect(s.yieldActive)
        s.userStop()
        #expect(s.stopped && !s.yieldActive && !s.yieldAcknowledged)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 1.1, data: ["label": "Thinking"]))
        #expect(s.stopped && !s.acceptsTakeover)

        // Interrupt while a confirmation pill is open declines confirm and does NOT enter yieldActive.
        s.resumeInput()
        var replies: [(String, Bool)] = []
        overlay.model.onConfirm = { replies.append(($0, $1)) }
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2.0, data: ["label": "Thinking"]))
        s.handle(Envelope(type: EventType.confirmRequest, ts: 2.0,
                          data: ["confirm_id": "cf1", "cmd_id": "c9", "summary": "click 10 10", "countdown_s": 10]))
        #expect(overlay.model.confirm != nil)
        s.userInput(.interrupt, from: ObservedInput(kind: .keyDown, keyCode: 0, time: 3.0))
        #expect(!s.yieldActive)
        #expect(overlay.model.confirm == nil && replies.contains { $0.0 == "cf1" && $0.1 == false })
    }

    @MainActor @Test func reducedGraceWindowDuplicateCmdSuppressionAndExpiredCmdDrop() async throws {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        #expect(s.submitTakeoverGraceSeconds == 0.6)

        // Duplicate command IDs after yield/resume must never execute twice.
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s1"]))
        var ran: [String] = []
        s.events.commandDone = { c, _ in ran.append(c.cmd_id) }
        s.handle(Envelope(type: EventType.commands, ts: 1,
                          data: ["cmds": [["cmd_id": "dup1", "line": "wait 10", "mode": "dry-run"]]]))
        try await Task.sleep(nanoseconds: 35_000_000)
        #expect(ran == ["dup1"])

        // Deliver the exact same cmd_id again after a soft yield + resume.
        s.handle(Envelope(type: EventType.labelUpdated, ts: 1.5, data: ["label": "Thinking"]))
        s.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 2.0))
        #expect(s.yieldActive)
        // Expired/late command arriving during yield is dropped.
        s.handle(Envelope(type: EventType.commands, ts: 2.1,
                          data: ["cmds": [["cmd_id": "stale_y", "line": "wait 10", "mode": "dry-run"]]]))
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2.2, data: ["label": "Waiting for you"]))
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2.5, data: ["label": "Thinking", "detail": "Resuming"]))
        s.handle(Envelope(type: EventType.commands, ts: 2.6,
                          data: ["cmds": [["cmd_id": "dup1", "line": "wait 10", "mode": "dry-run"],
                                          ["cmd_id": "fresh2", "line": "wait 10", "mode": "dry-run"]]]))
        try await Task.sleep(nanoseconds: 45_000_000)
        #expect(ran == ["dup1", "fresh2"])
    }

    @MainActor @Test func pointerTakeoverCancelsInFlightWaitAndEntersYield() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s1"]))
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Working"]))
        s.inFlight = WireCommand(cmdID: "w1", line: "wait 4000", mode: "dry-run")

        s.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 1.0, x: 120, y: 180))

        #expect(s.inFlight == nil)
        #expect(s.yieldActive)
        let nacks = sent.compactMap { try? $0.payload(InputNack.self) }
        #expect(nacks == [InputNack(scope: .pointer, cmdIDs: ["w1"], released: [])])
    }
}
