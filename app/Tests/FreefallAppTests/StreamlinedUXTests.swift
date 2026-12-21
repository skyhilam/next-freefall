import AppKit
import Foundation
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// In-memory defaults so no test touches ~/Library/Preferences.
private final class IsolatedDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: "freefall.tests.streamlined-ux")! }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) {
        if let value { values[key] = value } else { values.removeValue(forKey: key) }
    }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func bool(forKey key: String) -> Bool { (values[key] as? Bool) ?? false }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
}

private final class MockAudioInputs: AudioInputListing {
    let devices: [AudioInputDevice]
    init(_ devices: [AudioInputDevice] = [AudioInputDevice(id: 11, uid: "mock-ux-mic", name: "Mock UX Mic")]) {
        self.devices = devices
    }
    func inputDevices() -> [AudioInputDevice] { devices }
}

private final class MockMicStream: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    private(set) var starts = 0
    private(set) var stops = 0
    func start() throws { starts += 1 }
    func stop() { stops += 1 }
}

@MainActor
private func isolatedState(
    devices: [AudioInputDevice] = [AudioInputDevice(id: 11, uid: "mock-ux-mic", name: "Mock UX Mic")],
    mic: MockMicStream = MockMicStream(),
    seed: (IsolatedDefaults) -> Void = { _ in }
) throws -> (AppState, IsolatedDefaults, URL) {
    KeychainStore.service = "ai.freefall.streamlined-ux-tests"
    let defaults = IsolatedDefaults()
    defaults.set("OpenAI", forKey: "provider")
    defaults.set("gpt-6-luna", forKey: "model")
    seed(defaults)
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ff-streamlined-ux-\(UUID().uuidString)", isDirectory: true)
    let memory = MemoryStore(directory: tempDir)
    let state = AppState(store: defaults, memory: memory, microphones: MockAudioInputs(devices), mic: mic)
    state.keyIsSaved = { _ in true }
    state.hasKeychainItem = { _ in false }
    state.readBrainConfig = { nil }
    state.chatgptSignIn = .missing
    state.brainReportsDecider = "local"
    state.brainIsRunning = { false }
    state.checkCodexSignIn = { $0() }
    return (state, defaults, tempDir)
}

@MainActor
@Test func popoverPlaceholderSubmitRulesAndSettingsDeepLink() throws {
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    #expect(PopoverView.inputPlaceholder == "Control computer…")
    #expect(PopoverView.canSubmit("open Safari"))
    #expect(PopoverView.canSubmit("  scroll down\n"))
    #expect(!PopoverView.canSubmit(""))
    #expect(!PopoverView.canSubmit("   \t\n"))

    #expect(state.settingsPane == .general)
    state.selectSettingsPane(.models)
    #expect(state.settingsPane == .models)
    state.selectSettingsPane(.shortcuts)
    #expect(state.settingsPane == .shortcuts)
}

@Test func settingsPanesAreConsolidatedWithoutDuplicateSafetyOrAbout() {
    let panes = SettingsView.Pane.allCases
    #expect(panes == [.general, .models, .voice, .privacy, .shortcuts])
    #expect(panes.count == 5)
    #expect(panes.map(\.rawValue) == ["General", "Models", "Voice", "Safety & Privacy", "Shortcuts"])
    #expect(!panes.map(\.rawValue).contains("Safety"))
    #expect(!panes.map(\.rawValue).contains("About"))
}

@Test func progressiveDisclosureHelpersExpandOnlyWhenCustomizedOrRelevant() {
    // Brain server section: collapsed on defaults when idle/connected, open when customized or unreachable.
    #expect(!SettingsView.shouldExpandBrainAdvanced(
        brainURL: Freefall.defaultBrainURL, autoStartBrain: true, status: .off))
    #expect(!SettingsView.shouldExpandBrainAdvanced(
        brainURL: Freefall.defaultBrainURL, autoStartBrain: true, status: .connected))
    #expect(SettingsView.shouldExpandBrainAdvanced(
        brainURL: "ws://127.0.0.1:9999/v1/session", autoStartBrain: true, status: .connected))
    #expect(SettingsView.shouldExpandBrainAdvanced(
        brainURL: Freefall.defaultBrainURL, autoStartBrain: false, status: .connected))
    #expect(SettingsView.shouldExpandBrainAdvanced(
        brainURL: Freefall.defaultBrainURL, autoStartBrain: true, status: .unreachable("down")))

    // Overlay options: collapsed on defaults, expanded when any setting deviates.
    #expect(!SettingsView.shouldExpandOverlayAdvanced(followCursor: true, drawingOn: true, drawingsVisible: true))
    #expect(SettingsView.shouldExpandOverlayAdvanced(followCursor: false, drawingOn: true, drawingsVisible: true))
    #expect(SettingsView.shouldExpandOverlayAdvanced(followCursor: true, drawingOn: false, drawingsVisible: true))
    #expect(SettingsView.shouldExpandOverlayAdvanced(followCursor: true, drawingOn: true, drawingsVisible: false))

    // Local Whisper server: collapsed unless enabled.
    #expect(!SettingsView.shouldExpandLocalWhisperServer(voiceLocal: false))
    #expect(SettingsView.shouldExpandLocalWhisperServer(voiceLocal: true))

    // App notes: collapsed when empty with no error, expanded when notes exist or an error occurred.
    #expect(!SettingsView.shouldExpandAppNotes(appCount: 0, error: nil))
    #expect(SettingsView.shouldExpandAppNotes(appCount: 1, error: nil))
    #expect(SettingsView.shouldExpandAppNotes(appCount: 0, error: "Could not load notes"))
}

@MainActor
@Test func legacySpeedKeyIsIgnoredWhileExistingUserSettingsRemainPreserved() throws {
    let (state, defaults, tempDir) = try isolatedState { d in
        // Removed dead placebo key from older versions.
        d.set(0.0, forKey: "speed")
        // Real user settings and compatibility preferences.
        d.set("guide", forKey: "mode")
        d.set("sensitive", forKey: "pointerTolerance")
        d.set(false, forKey: "confirmRisky")
        d.set(7, forKey: "countdown")
        d.set("app", forKey: "captureMode")
        d.set("Safari", forKey: "privateApp")
        d.set(false, forKey: "hidePasswordManagers")
        d.set("yue", forKey: "voiceLanguage")
        d.set(true, forKey: "voiceOn")
        d.set(true, forKey: "voiceLocal")
        d.set("whisper:small", forKey: "speechModel")
        d.set(false, forKey: "autoStartBrain")
        d.set("ws://127.0.0.1:9999/v1/session", forKey: "brainURL")
        d.set(false, forKey: "showBuddy")
        d.set(false, forKey: "followCursor")
        d.set(false, forKey: "drawingOn")
        d.set(false, forKey: "drawingsVisible")
        d.set("fast", forKey: "cursorSpeed")
    }
    defer { try? FileManager.default.removeItem(at: tempDir) }

    #expect(state.mode == .drive)
    #expect(state.pointerTolerance == .assistive)
    #expect(state.confirmRisky == false)
    #expect(state.countdown == 7)
    #expect(state.captureMode == .app)
    #expect(state.privateApp == "Safari")
    #expect(state.hidePasswordManagers == false)
    #expect(state.voiceLanguage == "yue")
    #expect(state.voiceOn == true)
    #expect(state.voiceLocal == true)
    #expect(state.speechModel == "whisper:small")
    #expect(state.autoStartBrain == false)
    #expect(state.brainURL == "ws://127.0.0.1:9999/v1/session")
    #expect(state.showBuddy == false)
    #expect(state.followCursor == false)
    #expect(state.drawingOn == false)
    #expect(state.drawingsVisible == false)
    #expect(state.cursorSpeed == .fast)
    // Legacy dead preference key is harmlessly left untouched in existing defaults.
    #expect(defaults.object(forKey: "speed") as? Double == 0.0)
}

private func writeOffscreenPNG(_ view: NSView, to url: URL) throws {
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    #expect(!data.isEmpty)
    try data.write(to: url)
}

@MainActor
@Test func popoverOffscreenRenderAcrossCoreStates() async throws {
    _ = NSApplication.shared
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let pngDir = ProcessInfo.processInfo.environment["FREEFALL_AUDIT_PNG_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    if let pngDir { try FileManager.default.createDirectory(at: pngDir, withIntermediateDirectories: true) }

    state.status = .connected
    state.label = .idle
    state.tasks = []
    let limit: CGFloat = 720
    let host = PopoverView(state: state, maximumHeight: limit).makeController()
    #expect(host.preferredContentSize.width == PopoverView.popoverWidth)
    #expect(host.view.frame.width == PopoverView.popoverWidth)

    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .aqua)
    defer { window.orderOut(nil) }

    func settleSize(minHeight: CGFloat = 0, expectTallerThan: CGFloat = 0) async throws -> CGSize {
        var last = CGSize.zero
        for _ in 0..<40 {
            host.view.layoutSubtreeIfNeeded()
            let size = host.sizeThatFits(in: CGSize(width: PopoverView.popoverWidth, height: limit))
            if size.width == 360, size.height >= minHeight, size.height > expectTallerThan, size == last {
                window.setContentSize(size)
                host.view.layoutSubtreeIfNeeded()
                return size
            }
            last = size
            try await Task.sleep(for: .milliseconds(20))
        }
        window.setContentSize(last)
        host.view.layoutSubtreeIfNeeded()
        return last
    }

    func captureIfRequested(_ name: String) throws {
        guard let pngDir else { return }
        try writeOffscreenPNG(host.view, to: pngDir.appendingPathComponent("popover-\(name).png"))
    }

    // 1. idle-ready
    let idleSize = try await settleSize(minHeight: 120)
    #expect(idleSize.width == PopoverView.popoverWidth && idleSize.height > 120 && idleSize.height < limit)
    try captureIfRequested("idle-ready")

    // 2. draft-send
    state.draft = "Open Safari and check GitHub"
    #expect(PopoverView.canSubmit(state.draft))
    let draftSize = try await settleSize(minHeight: 120)
    #expect(draftSize.width == PopoverView.popoverWidth && draftSize.height > 0 && draftSize.height <= limit)
    try captureIfRequested("draft-send")
    state.draft = ""

    // 3. active-confirm
    var active = TaskRecord(id: "t1", run: "audit/1", title: "Send status email", state: "active", started: Date(), mode: "drive")
    active.steps = [
        Step(id: "c1", line: "open \"Mail\"", text: "Opened Mail", status: .done, act: 320),
        Step(id: "c2", line: "type \"Ready\"", text: "Typed \"Ready\"", status: .done, act: 140),
        Step(id: "c3", line: "click 500 240", text: "Click Send", status: .waiting),
    ]
    state.brainSession = "audit"
    state.tasks = [active]
    state.label = .waiting
    state.overlay.model.requestConfirm(id: "k1", summary: "Send email to team", countdown: 5)
    let activeSize = try await settleSize(expectTallerThan: idleSize.height)
    #expect(activeSize.width == PopoverView.popoverWidth && activeSize.height > idleSize.height && activeSize.height <= limit)
    try captureIfRequested("active-confirm")
    state.overlay.model.answerConfirm(false)
    state.tasks = []
    state.brainSession = nil

    // 4. paused
    state.label = .paused
    let pausedSize = try await settleSize(minHeight: idleSize.height)
    #expect(pausedSize.width == PopoverView.popoverWidth && pausedSize.height > 0 && pausedSize.height <= limit)
    try captureIfRequested("paused")
    state.resumeFromPause()
    #expect(state.label == .idle)

    // 5. demo-offer
    state.provider = "Demo"
    state.model = "demo"
    state.status = .off
    state.brainNote = nil
    #expect(state.modelOffer != nil)
    let demoSize = try await settleSize(minHeight: 120)
    #expect(demoSize.width == PopoverView.popoverWidth && demoSize.height > 0 && demoSize.height <= limit)
    try captureIfRequested("demo-offer")
}

@MainActor
@Test func onboardingOffscreenRenderAllFiveSteps() throws {
    _ = NSApplication.shared
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.agentAccounts = [.codex: .signedIn, .claude: .missing, .antigravity: .missing]
    state.captureMode = .screen
    state.voiceOn = true
    state.speechModel = ""
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))

    var install = SpeechInstall()
    for m in LocalSpeechModel.all { install.status(line: "\(m.id) missing") }

    let pngDir = ProcessInfo.processInfo.environment["FREEFALL_AUDIT_PNG_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    if let pngDir { try FileManager.default.createDirectory(at: pngDir, withIntermediateDirectories: true) }
    let scale: CGFloat = pngDir == nil ? 1 : 2
    let appearance = NSAppearance(named: .aqua)

    for step in OnboardingStep.allCases {
        let view = OnboardingView(
            state: state,
            flow: .walked(to: step),
            previewGrants: [true, false, false],
            speechPreview: install
        )
        .environment(\.onboardingStatic, true)
        .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        var cgImage: CGImage?
        if let appearance {
            appearance.performAsCurrentDrawingAppearance { cgImage = renderer.cgImage }
        } else {
            cgImage = renderer.cgImage
        }
        let image = try #require(cgImage, "\(step.name): failed to render")
        #expect(image.width == Int(720 * scale), "\(step.name): width \(image.width)")
        #expect(image.height == Int(700 * scale), "\(step.name): height \(image.height)")

        if let pngDir {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            #expect(!png.isEmpty)
            try png.write(to: pngDir.appendingPathComponent("onboarding-\(step.key).png"))
        }
    }
}

@MainActor
@Test func askClearsPausedYieldsFocusAndStopCancelsDelayedSubmit() async throws {
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.recordReadiness = { _ in }
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    state.status = .connecting  // avoid opening a real socket or brain

    // When focus was not yielded, ask runs synchronously and clears .paused -> .idle.
    state.label = .paused
    state.yieldFocusBeforeSubmit = { false }
    state.draft = "open TextEdit"
    state.ask("open TextEdit")
    #expect(state.label == .idle)
    #expect(state.draft.isEmpty)
    #expect(state.pendingText.map(\.text) == ["open TextEdit"])

    // When focus was yielded, submit waits briefly and stop() cancels it before enqueueing.
    state.pendingText.removeAll()
    state.label = .paused
    var yielded = 0
    state.yieldFocusBeforeSubmit = { yielded += 1; return true }
    state.submitFocusDelay = 0.2
    state.draft = "type cancelled"
    state.ask("type cancelled")
    #expect(yielded == 1)
    #expect(state.label == .idle)
    #expect(state.draft.isEmpty)
    #expect(state.pendingText.isEmpty)
    state.stop()
    try await Task.sleep(for: .milliseconds(260))
    #expect(state.pendingText.isEmpty)
}

@MainActor
@Test func noMicrophoneShowsHonestFallbackAndBlocksListeningAndLive() async throws {
    _ = NSApplication.shared
    let mic = MockMicStream()
    let (state, _, tempDir) = try isolatedState(devices: [], mic: mic)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.recordReadiness = { _ in }
    state.speechModel = ""
    state.voiceLocal = false
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: true)))
    state.status = .connected
    state.label = .idle

    #expect(!state.hasMicrophoneInput)

    state.startListening()
    #expect(!state.listening && mic.starts == 0)
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noMicrophoneNotice.short)
    #expect(state.answer == AppState.noMicrophoneNotice.full)
    #expect(state.answerIsProblem)

    state.answer = nil
    state.answerIsProblem = false
    state.setLive(true)
    #expect(!state.live && !state.wantsLive && mic.starts == 0)
    #expect(state.overlay.model.labelText == AppState.noMicrophoneNotice.short)
    #expect(state.answer == AppState.noMicrophoneNotice.full)

    let host = PopoverView(state: state, maximumHeight: 720).makeController()
    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .aqua)
    defer { window.orderOut(nil) }
    host.view.layoutSubtreeIfNeeded()
    let size = host.sizeThatFits(in: CGSize(width: PopoverView.popoverWidth, height: 720))
    window.setContentSize(size)
    host.view.layoutSubtreeIfNeeded()
    #expect(size.width == PopoverView.popoverWidth && size.height > 120)
    let rep = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
    host.view.cacheDisplay(in: host.view.bounds, to: rep)
    #expect(rep.representation(using: .png, properties: [:]) != nil)
}

@MainActor
@Test func taskOutcomeDistinguishesDonePreviewUnverifiedStoppedAndPausedHandoff() async throws {
    _ = NSApplication.shared
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let now = Date()

    let done = TaskRecord(id: "d1", title: "Done task", state: "done", started: now, ended: now.addingTimeInterval(2), mode: "drive")
    let preview = TaskRecord(id: "p1", title: "Dry preview", state: "done", started: now, ended: now.addingTimeInterval(1), mode: "dry-run")
    let unverified = TaskRecord(
        id: "u1", title: "Check file", state: "stopped", started: now, ended: now.addingTimeInterval(3), mode: "drive",
        notes: ["Not verified: file saved"]
    )
    let stopped = TaskRecord(
        id: "s1", title: "Draft note", state: "stopped", started: now, ended: now.addingTimeInterval(4), mode: "drive",
        notes: ["Stopped by user (Esc / Stop)."],
        steps: [
            Step(id: "c1", line: "open \"TextEdit\"", text: "Opened TextEdit", status: .done, ok: true),
            Step(id: "c2", line: "type \"hi\"", text: "Typed \"hi\"", status: .failed, ok: false),
        ]
    )
    #expect(done.outcome == .done && !done.isUnverified)
    #expect(preview.outcome == .preview && !preview.isUnverified)
    #expect(unverified.outcome == .unverified && unverified.isUnverified)
    #expect(stopped.outcome == .stopped && !stopped.isUnverified && stopped.completedStepCount == 1)
    #expect(stopped.latestNote == "Stopped by user (Esc / Stop).")

    let needsReply = TaskRecord(
        id: "nr1", title: "Reply to agy", state: "done", started: now, ended: now.addingTimeInterval(5), mode: "drive",
        notes: ["你指邊個分頁或者邊條問題？"],
        steps: [
            Step(id: "c1", line: "inspect 10 10 80 40", text: "Looked closer", status: .done, ok: true),
            Step(id: "c2", line: "say \"你指邊個分頁或者邊條問題？\"", text: "Said question", status: .done, ok: true),
        ]
    )
    let partial = TaskRecord(
        id: "pa1", title: "Follow up agy", state: "stopped", started: now, ended: now.addingTimeInterval(70), mode: "drive",
        notes: ["Paused at turn limit while waiting for screen updates (already ran: click, type, press return). Check the target window before retrying."],
        steps: [
            Step(id: "c1", line: "click 351 617", text: "Clicked", status: .done, ok: true),
            Step(id: "c2", line: "type \"hi\"", text: "Typed", status: .done, ok: true),
            Step(id: "c3", line: "press return", text: "Pressed return", status: .done, ok: true),
            Step(id: "c4", line: "wait 10000", text: "Waited", status: .done, ok: true),
        ]
    )
    #expect(needsReply.outcome == .needsReply && needsReply.outcomeLabel == "Needs reply")
    #expect(partial.outcome == .partial && partial.outcomeLabel == "Actions sent")

    state.tasks = [stopped, unverified, preview]
    state.status = .connected
    state.label = .working
    #expect(state.pausedHandoffSummary == "1 step done · Stopped by user (Esc / Stop).")

    // Calling stop() while connected and working sets .paused immediately.
    state.stop()
    #expect(state.label == .paused)

    // Popover renders cleanly with paused handoff summary and stopped/unverified/preview recent rows.
    let host = PopoverView(state: state, maximumHeight: 720).makeController()
    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .aqua)
    defer { window.orderOut(nil) }
    host.view.layoutSubtreeIfNeeded()
    let size = host.sizeThatFits(in: CGSize(width: PopoverView.popoverWidth, height: 720))
    window.setContentSize(size)
    host.view.layoutSubtreeIfNeeded()
    #expect(size.width == PopoverView.popoverWidth && size.height > 150)
    let rep = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
    host.view.cacheDisplay(in: host.view.bounds, to: rep)
    #expect(rep.representation(using: .png, properties: [:]) != nil)
}

@MainActor
@Test func submitFocusHandoffClosesPopoverAndCommandPanelAndAskWaitsUntilOwnAppYields() async throws {
    // 1. Popover + floating panel + active app: closes both, deactivates, activates previous app.
    var events: [String] = []
    let yieldedBoth = SubmitFocusHandoff.perform(
        popoverShown: true,
        panelVisible: true,
        panelKey: true,
        appActive: true,
        closePopover: { events.append("closePopover") },
        closePanel: { events.append("closePanel") },
        deactivateApp: { events.append("deactivate") },
        activatePreviousApp: { events.append("activatePrev"); return true }
    )
    #expect(yieldedBoth)
    #expect(events == ["closePopover", "closePanel", "deactivate", "activatePrev"])

    // 2. Nothing had focus: no side effects.
    events.removeAll()
    let yieldedNone = SubmitFocusHandoff.perform(
        popoverShown: false,
        panelVisible: false,
        panelKey: false,
        appActive: false,
        closePopover: { events.append("closePopover") },
        closePanel: { events.append("closePanel") },
        deactivateApp: { events.append("deactivate") },
        activatePreviousApp: { events.append("activatePrev"); return true }
    )
    #expect(!yieldedNone && events.isEmpty)

    // 3. AppState.ask polls briefly while own app is still frontmost, dispatching once yielded.
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.recordReadiness = { _ in }
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    state.status = .connecting
    state.yieldFocusBeforeSubmit = { true }
    state.submitFocusDelay = 0.03
    state.focusYieldPollInterval = 0.02
    state.focusYieldMaxWait = 2.5
    var checks = 0
    state.isOwnAppFrontmost = {
        checks += 1
        return checks < 3  // true on first 2 checks, false on 3rd
    }

    state.ask("FREEFALL CHECK")
    #expect(state.pendingText.isEmpty)
    for _ in 0..<200 where state.pendingText.isEmpty {
        try await Task.sleep(for: .milliseconds(15))
    }
    #expect(checks >= 3, "expected >= 3 frontmost checks, got \(checks)")
    #expect(state.pendingText.map(\.text) == ["FREEFALL CHECK"])

    // 4. Stop mid-poll cancels delayed submit.
    state.pendingText.removeAll()
    state.isOwnAppFrontmost = { true }
    state.ask("should cancel")
    try await Task.sleep(for: .milliseconds(45))
    state.stop()
    try await Task.sleep(for: .milliseconds(150))
    #expect(state.pendingText.isEmpty)

    // 5. Overlay Stop (session.userStop / .stopAll) propagates via events.stopped to AppState.
    var cfg = SessionConfig()
    cfg.mode = .dryRun
    cfg.captureEnabled = false
    let session = ClientSession(config: cfg)
    state.wire(session)
    state.session = session
    state.status = .connected
    state.label = .working
    state.pendingText = [PendingText(text: "queued")]
    session.stopAll()
    #expect(state.label == .paused)
    #expect(state.pendingText.isEmpty)
}

@MainActor @Test func taskBookClearsEndedOnReactivationAndLabelDetailTracksYieldState() throws {
    let t0 = Date(timeIntervalSince1970: 1_000)
    let t1 = Date(timeIntervalSince1970: 1_010)
    let t2 = Date(timeIntervalSince1970: 1_020)
    var records: [TaskRecord] = []
    TaskBook.update(TaskUpdated(taskID: "42", state: "active", title: "first"), session: "s1", mode: "drive", in: &records, now: t0)
    #expect(records[0].ended == nil)
    TaskBook.update(TaskUpdated(taskID: "42", state: "stopped", title: "first"), session: "s1", mode: "drive", in: &records, now: t1)
    #expect(records[0].ended == t1)
    TaskBook.update(TaskUpdated(taskID: "42", state: "active", title: "first"), session: "s1", mode: "drive", in: &records, now: t1)
    #expect(records[0].ended == nil)
    TaskBook.update(TaskUpdated(taskID: "42", state: "done", title: "first"), session: "s1", mode: "drive", in: &records, now: t2)
    #expect(records[0].ended == t2)

    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    var cfg = SessionConfig()
    cfg.mode = .dryRun
    cfg.captureEnabled = false
    let session = ClientSession(config: cfg)
    state.wire(session)
    state.session = session
    state.status = .connected
    session.events.label(LabelUpdated(label: "Waiting for you", detail: "Paused · resumes when idle"))
    #expect(state.label == .waiting && state.labelDetail == "Paused · resumes when idle")
    state.stop()
    #expect(state.label == .paused && state.labelDetail == nil)
    session.events.label(LabelUpdated(label: "Waiting for you", detail: "Paused · resumes when idle"))
    state.resumeFromPause()
    #expect(state.labelDetail == nil)
}

@MainActor @Test func taskRecordDisplayTitleFormattedAnswerLinksAndGuideMirror() throws {
    let longGuide = """
    # Freefall 接續操作與驗收指南

    > **建立時間**：2026-12-21
    \(String(repeating: "詳細內容說明與安全邊界檢查。\n", count: 600))
    """
    let rec = TaskRecord(
        id: "t-long",
        run: "s1/1",
        title: longGuide,
        state: "stopped",
        started: Date(timeIntervalSince1970: 1_000),
        ended: Date(timeIntervalSince1970: 1_018),
        mode: "drive",
        notes: ["## Checkpoint\n- 目標：唯讀探測"]
    )
    #expect(rec.isLongPrompt)
    #expect(!rec.displayTitle.hasPrefix("#"))
    #expect(rec.displayTitle == "Freefall 接續操作與驗收指南")
    #expect(rec.outcomeLabel == "Stopped")

    let attributed = FormattedAnswerView.attributed("**Bold** [click here](https://evil.example/a) <https://evil.example/b>")
    #expect(attributed.runs.allSatisfy { $0.link == nil })
    #expect(String(attributed.characters).contains("click here"))

    // Guide/overlay `answer` card mirrors into AppState.answer.
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    var cfg = SessionConfig()
    cfg.mode = .dryRun
    cfg.captureEnabled = false
    let session = ClientSession(config: cfg)
    state.wire(session)
    state.session = session
    state.status = .connected
    session.events.guide(GuideMark(kind: "answer", point: nil, rect: nil, label: "## Checkpoint\n- 已完成"))
    #expect(state.answer == "## Checkpoint\n- 已完成")
    #expect(!state.answerIsProblem)
}

@MainActor @Test func askRetriesExternalAppActivationOnceWhenOwnAppRemainsFrontmost() async throws {
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.recordReadiness = { _ in }
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    state.status = .connecting
    state.submitFocusDelay = 0.02
    state.focusYieldPollInterval = 0.02
    state.focusYieldMaxWait = 2.0
    state.yieldFocusBeforeSubmit = { true }
    var retries = 0
    var checks = 0
    state.isOwnAppFrontmost = {
        checks += 1
        return checks < 3
    }
    state.retryActivateExternalApp = {
        retries += 1
        return true
    }

    state.ask("pwd")
    for _ in 0..<100 where state.pendingText.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(retries == 1)
    #expect(state.pendingText.map(\.text) == ["pwd"])
}

@MainActor @Test func offscreenRenderLongMultilinePopoverAndHistory() throws {
    let (state, _, tempDir) = try isolatedState()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    state.status = .connected
    state.label = .working
    state.labelDetail = "Observing Terminal"
    state.mode = .drive
    state.draft = "請幫我喺隔離 Terminal 執行唯讀檢查：\npwd && git rev-parse --short HEAD\n唔好改任何檔案"
    state.answer = """
    ## Checkpoint
    - **目標**：確認工作樹基線與路徑
    - **結果**：`/Users/hotinlam/Sites/next-freefall` (`3f4444b`)
    ```sh
    pwd && git rev-parse --short HEAD && git status --short | wc -l
    ```
    1. 保留全部現存變更
    2. 不需要用戶手動貼上結果
    """
    let longGuide = "# Freefall 接續操作與驗收指南\n\n> **建立時間**：2026-12-21\n" + String(repeating: "長篇提示內容測試，確保 History 唔會變成一大面文字牆。\n", count: 220)
    let now = Date()
    let activeTask = TaskRecord(
        id: "active-1", run: "s1/1", title: longGuide, state: "active",
        started: now.addingTimeInterval(-9), mode: "drive",
        notes: ["Paused briefly for your pointer input; will re-observe and continue when idle."],
        steps: [
            Step(id: "c1", line: "click 320 260", text: "Focused visible Terminal window after Freefall yielded", status: .done, ok: true, see: 90, send: 60, think: 700, act: 120, app: 110, check: 40),
            Step(id: "c2", line: "type \"pwd && git rev-parse --short HEAD\"", text: "Typing read-only baseline check command into Terminal", status: .active, ok: true, see: 80, send: 50, think: 640, act: 0, app: 0, check: 0),
        ]
    )
    let stoppedTask = TaskRecord(
        id: "stop-1", run: "s1/2", title: "你幫我回覆一下 terminal agy 既問題", state: "stopped",
        started: now.addingTimeInterval(-120), ended: now.addingTimeInterval(-102), mode: "drive",
        notes: ["Stopped: no valid actions ran for several turns in a row"],
        steps: [
            Step(id: "s1", line: "inspect 198 529 969 83", text: "Looked closer", status: .done, ok: true, see: 190, send: 120, think: 980, act: 122, app: 0, check: 0),
            Step(id: "s2", line: "click 359 623", text: "Clicked (stale_target)", status: .failed, ok: false, see: 159, send: 110, think: 1100, act: 478, app: 243, check: 0),
        ]
    )
    let doneTask = TaskRecord(
        id: "done-1", run: "s1/3", title: longGuide, state: "done",
        started: now.addingTimeInterval(-360), ended: now.addingTimeInterval(-349), mode: "drive",
        notes: [
            "## 唯讀探測結果\n- 路徑：`/Users/hotinlam/Sites/next-freefall`\n- HEAD：`3f4444b`",
            "已完成核對，無修改任何檔案。",
        ],
        steps: [
            Step(id: "d1", line: "open \"Terminal\"", text: "Opened Terminal", status: .done, ok: true, see: 100, send: 80, think: 650, act: 220, app: 140, check: 60),
        ]
    )
    state.tasks = [activeTask, stoppedTask, doneTask]

    func renderPNG<V: View>(_ view: V, size: CGSize) throws -> Data {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw NSError(domain: "OffscreenRender", code: 1)
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        #expect(rep.pixelsWide >= Int(size.width))
        #expect(rep.pixelsHigh >= Int(size.height))
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "OffscreenRender", code: 2)
        }
        return data
    }

    let popView = PopoverView(state: state, maximumHeight: 760).background(P.surface)
    let popHost = NSHostingView(rootView: popView.environment(\.colorScheme, .light))
    let popSize = CGSize(width: PopoverView.popoverWidth, height: min(760, max(500, popHost.fittingSize.height)))
    let popPNG = try renderPNG(popView, size: popSize)
    #expect(!popPNG.isEmpty)

    let histView = HistoryView(state: state, selection: doneTask.id)
    let histPNG = try renderPNG(histView, size: CGSize(width: 860, height: 580))
    #expect(!histPNG.isEmpty)

    if let dir = ProcessInfo.processInfo.environment["FREEFALL_AUDIT_PNG_DIR"], !dir.isEmpty {
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try popPNG.write(to: out.appendingPathComponent("popover-long.png"))
        try histPNG.write(to: out.appendingPathComponent("history-long.png"))
    }
}

@Test func submitFocusHandoffSkipsWindowlessLastExternalApp() {
    let own: pid_t = 100
    let textEdit: pid_t = 200
    let terminal: pid_t = 300
    let safari: pid_t = 400

    // Ghost windowless TextEdit is absent from visibleWindowOwnerPIDs -> prefer topmost visible Terminal.
    #expect(
        SubmitFocusHandoff.preferredExternalPID(
            lastPID: textEdit,
            ownPID: own,
            visibleWindowOwnerPIDs: [own, terminal, safari]
        ) == terminal
    )
    // When lastPID actually has a visible window, keep it.
    #expect(
        SubmitFocusHandoff.preferredExternalPID(
            lastPID: textEdit,
            ownPID: own,
            visibleWindowOwnerPIDs: [safari, textEdit]
        ) == textEdit
    )
    // Ignore ownPID even if passed as lastPID.
    #expect(
        SubmitFocusHandoff.preferredExternalPID(
            lastPID: own,
            ownPID: own,
            visibleWindowOwnerPIDs: [own, terminal]
        ) == terminal
    )
    // No visible external windows -> nil (caller falls back to lastExternalApp if alive).
    #expect(
        SubmitFocusHandoff.preferredExternalPID(
            lastPID: textEdit,
            ownPID: own,
            visibleWindowOwnerPIDs: [own]
        ) == nil
    )
}
