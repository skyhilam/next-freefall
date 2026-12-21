import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Offline regression tests covering Swift client alignment gaps:
/// - Scoped NACK (`pointer`, `keyboard`, `all`, `escape`, `permission`, `user-input`)
/// - Structural stale-frame checks (`display`, `size`, `region`)
/// - Native-resolution `inspect` planning, privacy masking, hold refusal, and dispatch
@Suite struct SkydiveClientGapTests {
    static let mainDisplay = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 640, heightPt: 480, scale: 2)
    static let mainMapping = Mapping(shotW: 640, shotH: 480, display: mainDisplay)

    static func sentEvents(on session: ClientSession) -> () -> [Envelope] {
        var sent: [Envelope] = []
        session.connection.sentTap = { sent.append($0) }
        return { sent }
    }

    static func stripedBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        #expect(status == kCVReturnSuccess)
        let pb = try #require(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = (x % 2 == 0) ? 0 : 255
                let i = y * bpr + x * 4
                base[i] = v
                base[i + 1] = v
                base[i + 2] = v
                base[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    static func whiteBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pb = try #require(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddress(pb), 255, CVPixelBufferGetBytesPerRow(pb) * height)
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    static func lumaStddev(_ jpeg: Data) -> Double {
        let img = MaskTests.luma(jpeg)
        let values = img.px.map(Double.init)
        let mean = values.reduce(0, +) / Double(max(1, values.count))
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(1, values.count))
        return sqrt(variance)
    }

    static func readySession(mode: InputMode = .drive, driveConsent: Bool = true) -> (ClientSession, () -> [Envelope]) {
        var cfg = SessionConfig()
        cfg.mode = mode
        cfg.driveConsent = driveConsent
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg)
        let getSent = sentEvents(on: s)
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s1"]))
        s.latest = Self.mainMapping
        return (s, getSent)
    }

    static func nacks(_ events: [Envelope]) -> [InputNack] {
        events.filter { $0.type == EventType.inputNack }.compactMap { try? $0.payload(InputNack.self) }
    }

    static func results(_ events: [Envelope]) -> [CommandResult] {
        events.filter { $0.type == EventType.commandResults }
            .compactMap { try? $0.payload(CommandResults.self) }
            .flatMap(\.results)
    }

    // MARK: - NACK Scopes

    @MainActor @Test func nackScopeMappingMatchesObservedInputKind() {
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .mouseMove, time: 0)) == .pointer)
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .mouseDown, time: 0)) == .pointer)
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .mouseDrag, time: 0)) == .pointer)
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .scroll, time: 0)) == .pointer)
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .keyDown, keyCode: 0, time: 0)) == .keyboard)
        #expect(ClientSession.nackScope(for: ObservedInput(kind: .flagsChanged, time: 0, flags: 1)) == .keyboard)
        #expect(ClientSession.nackScope(for: nil) == .userInput)
    }

    @MainActor @Test func mouseInputEmitsPointerNackAndDropsPointerCommand() {
        let (s, getSent) = Self.readySession(mode: .dryRun)
        s.inFlight = WireCommand(cmdID: "ptr1", line: "click 10 20", mode: "dry-run")
        s.queue = [WireCommand(cmdID: "ptr2", line: "drag 10 20 50 50", mode: "dry-run")]
        s.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 1.0))

        let list = Self.nacks(getSent())
        #expect(list.count == 1)
        #expect(list[0].scope == .pointer)
        #expect(list[0].cmd_ids == ["ptr1", "ptr2"])
        #expect(s.inFlight == nil && s.queue.isEmpty)
    }

    @MainActor @Test func keyboardAndAllAndEscapeNacksStopWorkAndEmitExactScopes() {
        // Keyboard input emits `.keyboard`, cancels queued commands, releases holds.
        let (sk, getK) = Self.readySession(mode: .dryRun)
        _ = sk.simulation.execute(.hold(key: "shift"), mapping: nil)
        sk.inFlight = WireCommand(cmdID: "k1", line: "type \"hello\"", mode: "dry-run")
        sk.queue = [WireCommand(cmdID: "k2", line: "click 10 20", mode: "dry-run")]
        sk.userInput(.interrupt, from: ObservedInput(kind: .keyDown, keyCode: 0, time: 1.0))
        let kn = Self.nacks(getK())
        #expect(kn.count == 1 && kn[0].scope == .keyboard && kn[0].cmd_ids == ["k1", "k2"])
        #expect(sk.simulation.held.isEmpty && sk.inFlight == nil && sk.queue.isEmpty)

        // stopAll() emits `.all` and sets stopped = true.
        let (sa, getA) = Self.readySession(mode: .dryRun)
        sa.inFlight = WireCommand(cmdID: "a1", line: "wait 5000", mode: "dry-run")
        sa.stopAll()
        let an = Self.nacks(getA())
        #expect(an.count == 1 && an[0].scope == .all && an[0].cmd_ids == ["a1"])
        #expect(sa.stopped && sa.inFlight == nil && sa.queue.isEmpty)

        // Esc twice emits `.escape` and sets stopped = true.
        let (se, getE) = Self.readySession(mode: .dryRun)
        se.inFlight = WireCommand(cmdID: "e1", line: "wait 5000", mode: "dry-run")
        se.userInput(.killAll)
        let en = Self.nacks(getE())
        #expect(en.count == 1 && en[0].scope == .escape && en[0].cmd_ids == ["e1"])
        #expect(se.stopped)
    }

    @MainActor @Test func pointerNackPreservesUnaffectedNonPointerCommandAndDropsOnlyQueuedPointer() {
        // Case 1: Only non-pointer command in flight, no queued pointer, shift held.
        let (s, getSent) = Self.readySession(mode: .dryRun)
        _ = s.simulation.execute(.hold(key: "shift"), mapping: nil)
        let active = WireCommand(cmdID: "t1", line: "type \"note\"", mode: "dry-run")
        s.inFlight = active
        s.userInput(.interrupt, from: ObservedInput(kind: .mouseMove, time: 1.0, x: 100, y: 100))
        // Duplicate pointer NACK for the same non-pointer command is deduplicated.
        s.userInput(.interrupt, from: ObservedInput(kind: .mouseMove, time: 1.1, x: 140, y: 100))
        let n1 = Self.nacks(getSent())
        #expect(n1.count == 1)
        #expect(n1[0] == InputNack(scope: .pointer, cmdIDs: [], released: []))
        #expect(s.inFlight?.cmd_id == "t1")
        #expect(s.simulation.held.keys == ["shift"])

        // Case 2: Queued pointer command (and trailing dependent command) dropped while active `type` keeps running.
        let (s2, getSent2) = Self.readySession(mode: .dryRun)
        s2.inFlight = WireCommand(cmdID: "t2", line: "type \"keep\"", mode: "dry-run")
        s2.queue = [
            WireCommand(cmdID: "w1", line: "wait 50", mode: "dry-run"),
            WireCommand(cmdID: "p1", line: "click 50 50", mode: "dry-run"),
            WireCommand(cmdID: "t3", line: "type \"after-click\"", mode: "dry-run"),
        ]
        s2.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 2.0))
        let n2 = Self.nacks(getSent2())
        #expect(n2.count == 1)
        #expect(n2[0] == InputNack(scope: .pointer, cmdIDs: ["p1", "t3"], released: []))
        #expect(s2.inFlight?.cmd_id == "t2")
        #expect(s2.queue.map(\.cmd_id) == ["w1"])

        // Case 3: Mouse button held interrupts even a non-pointer in-flight command and releases the button.
        let (s3, getSent3) = Self.readySession(mode: .dryRun)
        _ = s3.simulation.execute(.holdMouse(button: .left), mapping: Self.mainMapping)
        s3.inFlight = WireCommand(cmdID: "t4", line: "type \"x\"", mode: "dry-run")
        s3.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 3.0))
        let n3 = Self.nacks(getSent3())
        #expect(n3.count == 1 && n3[0].scope == .pointer && n3[0].cmd_ids == ["t4"])
        #expect(n3[0].released == ["mouse_left"] && s3.simulation.held.isEmpty && s3.inFlight == nil)
    }

    @Test func executorReleaseMouseOnlyLeavesHeldKeysIntact() {
        let poster = RecordingPoster()
        let e = Executor(mode: .drive, poster: poster)
        #expect(e.execute(.hold(key: "shift"), mapping: nil).ok)
        #expect(e.execute(.holdMouse(button: .left), mapping: Self.mainMapping).ok)
        let released = e.releaseMouseOnly()
        #expect(released == ["mouse_left"])
        #expect(e.held.button == nil && e.held.keys == ["shift"])
        #expect(e.releaseMouseOnly().isEmpty)
    }

    // MARK: - Structural Stale Frame Check

    @Test func frameHistoryRejectsStructuralMismatchWithinTimeWindow() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 10.0, changedRect: [], display: 1, size: (800, 600), region: [0, 0, 800, 600])
        h.record(seq: 2, ts: 10.1, changedRect: [], display: 1, size: (800, 600), region: [0, 0, 800, 600])
        #expect(!h.isStale(seq: 1, now: 10.2, point: (100, 100)))

        var hd = FrameHistory(staleMs: 1500)
        hd.record(seq: 1, ts: 10.0, changedRect: [], display: 1, size: (800, 600), region: [0, 0, 800, 600])
        hd.record(seq: 2, ts: 10.1, changedRect: [], display: 2, size: (800, 600), region: [0, 0, 800, 600])
        #expect(hd.isStale(seq: 1, now: 10.2, point: (100, 100)))

        var hs = FrameHistory(staleMs: 1500)
        hs.record(seq: 1, ts: 10.0, changedRect: [], display: 1, size: (800, 600), region: [0, 0, 800, 600])
        hs.record(seq: 2, ts: 10.1, changedRect: [], display: 1, size: (640, 480), region: [0, 0, 640, 480])
        #expect(hs.isStale(seq: 1, now: 10.2, point: (100, 100)))

        var hr = FrameHistory(staleMs: 1500)
        hr.record(seq: 1, ts: 10.0, changedRect: [], display: 1, size: (800, 600), region: [0, 0, 800, 600])
        hr.record(seq: 2, ts: 10.1, changedRect: [], display: 1, size: (800, 600), region: [20, 0, 800, 600])
        #expect(hr.isStale(seq: 1, now: 10.2, point: (100, 100)))
    }

    // MARK: - Native-Resolution Inspect Planning & Privacy

    @Test func inspectPlanComputesRetinaNativeSizeAndRejectsInvalidOrCrossDisplay() throws {
        let full = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2)
        let m = Mapping(shotW: 1280, shotH: 831, display: full)
        let plan = try #require(ScreenCapturer.inspectPlan(x: 100, y: 200, w: 80, h: 60, mapping: m, fullDisplay: full))
        #expect(plan.config.width == Int(((80.0 * 1512.0 / 1280.0) * 2.0).rounded()))
        #expect(plan.config.height == Int(((60.0 * 982.0 / 831.0) * 2.0).rounded()))
        #expect(plan.area.id == 1)

        // Clamps partial edge box.
        let edge = try #require(ScreenCapturer.inspectPlan(x: 1260, y: 800, w: 100, h: 100, mapping: m, fullDisplay: full))
        #expect(edge.config.width > 0 && edge.config.height > 0)

        // Rejects tiny (<2px), out-of-bounds, and cross-display requests.
        #expect(ScreenCapturer.inspectPlan(x: 10, y: 10, w: 1, h: 10, mapping: m, fullDisplay: full) == nil)
        #expect(ScreenCapturer.inspectPlan(x: 2000, y: 10, w: 40, h: 40, mapping: m, fullDisplay: full) == nil)
        let other = DisplayGeometry(id: 2, x: -1920, y: 0, widthPt: 1920, heightPt: 1080, scale: 1)
        #expect(ScreenCapturer.inspectPlan(x: 10, y: 10, w: 40, h: 40, mapping: m, fullDisplay: other) == nil)

        // Caps edges above maxInspectEdge proportionally.
        let huge = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 3000, heightPt: 1500, scale: 2)
        let hm = Mapping(shotW: 3000, shotH: 1500, display: huge)
        let capped = try #require(ScreenCapturer.inspectPlan(x: 0, y: 0, w: 3000, h: 1500, mapping: hm, fullDisplay: huge))
        #expect(capped.config.width <= ScreenCapturer.maxInspectEdge)
        #expect(capped.config.height <= ScreenCapturer.maxInspectEdge)
        #expect(capped.config.width * capped.config.height <= ScreenCapturer.maxInspectPixels)
    }

    @Test func captureInspectRegionPreservesContrastRedactsPasswordsAndRespectsHolds() async throws {
        let cap = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { _ in }
        cap.fullDisplay = Self.mainDisplay
        cap.display = Self.mainDisplay
        cap.secureFields = { _ in .mask([]) }
        let stripes = try Self.stripedBuffer(width: 100, height: 100)
        cap.snapshot = { _, done in done(stripes) }

        let crop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        let good = try #require(crop)
        #expect(good.width == 100 && good.height == 100)
        #expect(Self.lumaStddev(good.jpeg) > 80)

        // Password field inside ROI is redacted to black.
        cap.secureFields = { _ in .mask([CGRect(x: 10, y: 10, width: 50, height: 50)]) }
        let white = try Self.whiteBuffer(width: 100, height: 100)
        cap.snapshot = { _, done in done(white) }
        let redactedCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        let r = try #require(redactedCrop)
        #expect(MaskTests.luma(r.jpeg).px[50 * 100 + 50] < 10)

        // Held states return nil and leak no pixels.
        for hold in [SecureFieldMask.Hold.noBounds, .noAccess] {
            cap.secureFields = { _ in .hold(hold) }
            let heldCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
                cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
            }
            #expect(heldCrop == nil)
        }

        // regionPending / movingTo / stopped / changed filterGeneration return nil.
        cap.secureFields = { _ in .mask([]) }
        cap.queue.sync { cap.regionPending = true }
        let pendingCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        #expect(pendingCrop == nil)
        cap.queue.sync { cap.regionPending = false; cap.movingTo = 2 }
        let movingCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        #expect(movingCrop == nil)
        cap.queue.sync { cap.movingTo = nil }
        cap.snapshot = { _, done in
            cap.filterGeneration &+= 1
            done(white)
        }
        let staleGenCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        #expect(staleGenCrop == nil)
        cap.stop()
        let stoppedCrop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        #expect(stoppedCrop == nil)
    }

    @Test func captureInspectRegionMasksOutsideWindowInPrivateMode() async throws {
        var opts = CaptureOptions()
        opts.mode = .app
        opts.targetApp = "FixtureApp"
        let cap = ScreenCapturer(options: opts, clock: SessionClock()) { _ in }
        cap.fullDisplay = Self.mainDisplay
        cap.display = Self.mainDisplay
        cap.bound = ProcessIdentity(pid: getpid(), startSec: 0, startUsec: 0)
        // Use real identity of self so `boundAlive` stays true offline.
        if let real = ProcessIdentity.of(getpid()) { cap.bound = real }
        cap.secureFields = { _ in .mask([]) }
        // Only the left half of the 50x50 pt ROI belongs to the target window.
        cap.appWindows = { _ in [(x: 10, y: 10, w: 25, h: 50)] }
        let white = try Self.whiteBuffer(width: 100, height: 100)
        cap.snapshot = { _, done in done(white) }

        let crop: ScreenCapturer.InspectCrop? = await withCheckedContinuation { cont in
            cap.captureInspectRegion(x: 10, y: 10, w: 50, h: 50, mapping: Self.mainMapping) { cont.resume(returning: $0) }
        }
        let out = try #require(crop)
        let luma = MaskTests.luma(out.jpeg)
        #expect(luma.px[50 * 100 + 20] > 240)  // inside target window
        #expect(luma.px[50 * 100 + 80] < 10)   // outside target window -> masked black
    }

    // MARK: - ClientSession Inspect Dispatch

    @MainActor @Test func sessionInspectAttachesCropFallsBackOnNilAndTimeoutAndCancelsOnNack() async throws {
        func waitForResult(_ get: () -> [Envelope]) async {
            for _ in 0..<100 where Self.results(get()).isEmpty {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let jpeg = try #require(ClientSession.grayJPEG(width: 80, height: 60))

        // 1) Success path attaches observed.inspect with jpeg/width/height.
        let (s1, get1) = Self.readySession(mode: .drive)
        s1.inspectCapture = { _, _, _, _, _, done in done(ScreenCapturer.InspectCrop(jpeg: jpeg, width: 80, height: 60)) }
        s1.handle(Envelope(type: EventType.commands, ts: 1,
                           data: ["cmds": [["cmd_id": "ins1", "line": "inspect 10 10 40 30", "mode": "drive"]]]))
        await waitForResult(get1)
        let r1 = try #require(Self.results(get1()).first)
        #expect(r1.ok && r1.cmd_id == "ins1")
        #expect(r1.observed?["via"]?.string == "high-res-inspect")
        #expect(r1.observed?["inspect"]?["width"]?.int == 80)
        #expect(r1.observed?["inspect"]?["height"]?.int == 60)
        #expect(r1.observed?["inspect"]?["jpeg"]?.string == jpeg.base64EncodedString())

        // 2) Nil crop falls back cleanly to ok: true without observed.inspect.
        let (s2, get2) = Self.readySession(mode: .drive)
        s2.inspectCapture = { _, _, _, _, _, done in done(nil) }
        s2.handle(Envelope(type: EventType.commands, ts: 1,
                           data: ["cmds": [["cmd_id": "ins2", "line": "inspect 10 10 40 30", "mode": "drive"]]]))
        await waitForResult(get2)
        let r2 = try #require(Self.results(get2()).first)
        #expect(r2.ok && r2.observed?["inspect"] == nil)

        // 3) Stalled inspect capture hits timeout and finishes cleanly without hanging pump.
        let (s3, get3) = Self.readySession(mode: .drive)
        s3.inspectTimeoutSeconds = 0.05
        s3.inspectCapture = { _, _, _, _, _, _ in }  // never calls back
        s3.handle(Envelope(type: EventType.commands, ts: 1,
                           data: ["cmds": [["cmd_id": "ins3", "line": "inspect 10 10 40 30", "mode": "drive"]]]))
        await waitForResult(get3)
        let r3 = try #require(Self.results(get3()).first)
        #expect(r3.ok && r3.cmd_id == "ins3" && r3.observed?["inspect"] == nil && s3.inFlight == nil)

        // 4) Halt/NACK mid-inspect cancels cleanly without emitting stale result.
        let (s4, get4) = Self.readySession(mode: .drive)
        var delayed: ((ScreenCapturer.InspectCrop?) -> Void)?
        s4.inspectCapture = { _, _, _, _, _, done in delayed = done }
        s4.handle(Envelope(type: EventType.commands, ts: 1,
                           data: ["cmds": [["cmd_id": "ins4", "line": "inspect 10 10 40 30", "mode": "drive"]]]))
        try await Task.sleep(nanoseconds: 40_000_000)
        s4.stopAll()
        delayed?(ScreenCapturer.InspectCrop(jpeg: jpeg, width: 80, height: 60))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(Self.results(get4()).isEmpty)
        #expect(Self.nacks(get4()).first?.scope == .all)

        // 5) Background mode with a missing target app returns no_target_app and never invokes inspectCapture.
        let (s5, get5) = Self.readySession(mode: .background)
        s5.executor.targetApp = "NonexistentAppXYZ999"
        var captureCalled = false
        s5.inspectCapture = { _, _, _, _, _, done in captureCalled = true; done(nil) }
        s5.handle(Envelope(type: EventType.commands, ts: 1,
                           data: ["cmds": [["cmd_id": "ins5", "line": "inspect 10 10 40 30", "mode": "background"]]]))
        await waitForResult(get5)
        let r5 = try #require(Self.results(get5()).first)
        #expect(!r5.ok && r5.error == "no_target_app" && !captureCalled)
    }

    @MainActor @Test func pointerNackUsesReleaseMouseOnlyAndKeepsKeyboardHoldsAndContinuingCommands() async throws {
        // Case A: shift + mouse_left both held while pointer command runs -> pointer NACK releases ONLY mouse_left.
        let (s1, get1) = Self.readySession(mode: .dryRun)
        _ = s1.simulation.execute(.hold(key: "shift"), mapping: nil)
        _ = s1.simulation.execute(.holdMouse(button: .left), mapping: Self.mainMapping)
        s1.inFlight = WireCommand(cmdID: "drag1", line: "drag 10 10 50 50", mode: "dry-run")
        s1.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 1.0))

        let n1 = Self.nacks(get1())
        #expect(n1.count == 1 && n1[0].scope == .pointer)
        #expect(n1[0].released == ["mouse_left"])
        #expect(s1.simulation.held.button == nil)
        #expect(s1.simulation.held.keys == ["shift"])

        // Case B: active non-pointer command + queued pointer command -> pointer NACK drops queued pointer,
        // keeps non-pointer running, and does NOT deadlock future commands with takeoverPending = true.
        let (s2, get2) = Self.readySession(mode: .dryRun)
        var done: [String] = []
        s2.events.commandDone = { c, _ in done.append(c.cmd_id) }
        s2.inFlight = WireCommand(cmdID: "type1", line: "type \"keep\"", mode: "dry-run")
        s2.queue = [WireCommand(cmdID: "clk1", line: "click 50 50", mode: "dry-run")]
        s2.userInput(.interrupt, from: ObservedInput(kind: .mouseDown, time: 2.0))

        let n2 = Self.nacks(get2())
        #expect(n2.count == 1 && n2[0] == InputNack(scope: .pointer, cmdIDs: ["clk1"], released: []))
        #expect(s2.inFlight?.cmd_id == "type1" && s2.queue.isEmpty)

        s2.finish(WireCommand(cmdID: "type1", line: "type \"keep\"", mode: "dry-run"), ExecOutcome(ok: true, via: "dry-run"))
        s2.handle(Envelope(type: EventType.commands, ts: 3,
                           data: ["cmds": [["cmd_id": "next1", "line": "wait 10", "mode": "dry-run"]]]))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(done.contains("next1"))
    }
}
