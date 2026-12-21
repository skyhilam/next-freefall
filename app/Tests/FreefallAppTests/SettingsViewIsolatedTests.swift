import AppKit
import Foundation
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// In-memory defaults so isolated Settings tests never touch ~/Library/Preferences.
private final class InMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: "freefall.tests.settings-isolated")! }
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

private final class FakeLoginItemService: LoginItemService {
    var state: LoginItemState = .off
    var calls: [String] = []
    func register() throws {
        calls.append("register")
        state = .on
    }
    func unregister() throws {
        calls.append("unregister")
        state = .off
    }
}

private final class FakeAudioInputs: AudioInputListing {
    let devices: [AudioInputDevice]
    init(_ devices: [AudioInputDevice] = [AudioInputDevice(id: 7, uid: "mock-mic-1", name: "Mock Studio Mic")]) {
        self.devices = devices
    }
    func inputDevices() -> [AudioInputDevice] { devices }
}

private final class FakeMicStream: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    func start() throws {}
    func stop() {}
}

private final class FakePasteboard: PasteboardWriting {
    var text: String?
    func write(_ text: String) -> Bool {
        self.text = text
        return true
    }
}

private final class HarnessData {
    var keys: [String: String] = ["OPENAI_API_KEY": "sk-mock-1234567890"]
    var notesStore: [String: [String]] = [:]
    var simulateNotesError: String?
    var openSystemSettingsCalls: [String] = []
    var fetchModelCalls = 0
    var inspectKeyCalls = 0
    var saveKeyCalls = 0
    var appNotesToolCalls: [[String]] = []
}

@MainActor
private final class IsolatedSettingsHarness {
    let defaults = InMemoryDefaults()
    let tempDir: URL
    let memory: MemoryStore
    let loginService = FakeLoginItemService()
    let pasteboard = FakePasteboard()
    let state: AppState
    let appNotesModel: AppNotesModel
    let services: SettingsServices
    let data = HarnessData()

    var keys: [String: String] {
        get { data.keys }
        set { data.keys = newValue }
    }
    var notesStore: [String: [String]] {
        get { data.notesStore }
        set { data.notesStore = newValue }
    }
    var simulateNotesError: String? {
        get { data.simulateNotesError }
        set { data.simulateNotesError = newValue }
    }
    var openSystemSettingsCalls: [String] { data.openSystemSettingsCalls }
    var fetchModelCalls: Int { data.fetchModelCalls }
    var inspectKeyCalls: Int { data.inspectKeyCalls }
    var saveKeyCalls: Int { data.saveKeyCalls }

    init() {
        KeychainStore.service = "ai.freefall.settings-isolated-tests"
        defaults.set("OpenAI", forKey: "provider")
        defaults.set("gpt-6-luna", forKey: "model")
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ff-settings-isolated-\(UUID().uuidString)", isDirectory: true)
        memory = MemoryStore(directory: tempDir)
        state = AppState(
            store: defaults,
            memory: memory,
            loginItem: LaunchAtLogin(service: loginService),
            microphones: FakeAudioInputs(),
            mic: FakeMicStream()
        )
        state.pasteboard = pasteboard
        state.chatgptSignIn = .missing
        state.brainReportsDecider = "local"
        state.brainIsRunning = { false }
        state.checkCodexSignIn = { $0() }
        state.readBrainConfig = { nil }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }

        let notes = AppNotesModel(appPath: "/nonexistent/Freefall.app")
        notes.listRunningApps = { [("Mock Safari", true), ("Mock Notes", true), ("Freefall", true)] }
        notes.ownAppName = { "Freefall" }
        appNotesModel = notes

        var install = SpeechInstall()
        for m in LocalSpeechModel.all { install.status(line: "\(m.id) missing") }

        let data = self.data
        state.keyIsSaved = { data.keys[$0] != nil }
        state.hasKeychainItem = { data.keys[$0] != nil }

        services = SettingsServices(
            fetchModels: { provider, _, _, _ in
                data.fetchModelCalls += 1
                return ModelCatalog.suggestedResult(provider: provider)
            },
            inspectKey: { _, _, _, _ in
                data.inspectKeyCalls += 1
                return KeyCheck.Outcome(verdict: .valid, host: "mock.local")
            },
            readKey: { data.keys[$0] },
            hasKey: { data.keys[$0] != nil },
            saveKey: { value, account in
                data.saveKeyCalls += 1
                data.keys[account] = value
                return true
            },
            listShareableApps: { ["Mock Safari", "Mock Notes"] },
            systemVoices: { [("mock.en", "Mock Voice (en-US)")] },
            openSystemSettings: { pane in data.openSystemSettingsCalls.append(pane) },
            makeMicPermission: { MainActor.assumeIsolated { MicrophonePermission(readStatus: { .authorized }, request: { false }) } },
            makeAppNotes: { notes },
            makeSpeechModels: { SpeechModels(preview: install) },
            autoRefreshSpeechModels: false,
            autoLoadModels: false
        )

        notes.executeOverride = { args in
            data.appNotesToolCalls.append(args)
            if let err = data.simulateNotesError {
                return AppNotes.Answer(ok: false, error: err, app: nil, apps: data.notesStore, enabled: true)
            }
            if args.count >= 5, args[4] == "list" {
                return AppNotes.Answer(ok: true, error: nil, app: nil, apps: data.notesStore, enabled: true)
            }
            if args.count >= 8, args[4] == "add", args[5] == "--" {
                data.notesStore[args[6], default: []].append(args[7])
                return AppNotes.Answer(ok: true, error: nil, app: args[6], apps: data.notesStore, enabled: true)
            }
            if args.count >= 7, args[4] == "remove", args[5] == "--" {
                data.notesStore.removeValue(forKey: args[6])
                return AppNotes.Answer(ok: true, error: nil, app: args[6], apps: data.notesStore, enabled: true)
            }
            return nil
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private func captureOffscreen(_ view: NSView, to url: URL?) throws {
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    #expect(!data.isEmpty)
    if let url { try data.write(to: url) }
}

@MainActor
@Suite struct SettingsViewIsolatedTests {
    @Test func productionDefaultsAndAppChoicesCompatibility() {
        #expect(SettingsServices.live.autoLoadModels)
        #expect(SettingsServices.live.autoRefreshSpeechModels)
        #expect(AppNotesModel().executeOverride == nil)

        #expect(SettingsView.appChoices("SavedApp", listApps: { ["Notes", "Safari"] }) == ["SavedApp", "Notes", "Safari"])
        #expect(SettingsView.appChoices("Safari", listApps: { ["Notes", "Safari"] }) == ["Notes", "Safari"])
        #expect(SettingsView.appChoices("", listApps: { ["Notes", "Safari"] }) == ["Notes", "Safari"])
    }

    @Test func allFiveSettingsPanesRenderOffscreenInLightAndDarkWithoutSideEffects() async throws {
        _ = NSApplication.shared
        let harness = IsolatedSettingsHarness()
        defer { harness.cleanup() }
        let pngDir = ProcessInfo.processInfo.environment["FREEFALL_AUDIT_PNG_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let pngDir { try FileManager.default.createDirectory(at: pngDir, withIntermediateDirectories: true) }

        func renderPane(_ name: String, pane: SettingsView.Pane, scheme: ColorScheme = .light) async throws {
            harness.state.selectSettingsPane(pane)
            let root = SettingsView(state: harness.state, services: harness.services)
                .environment(\.colorScheme, scheme)
            let host = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: host)
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.setContentSize(CGSize(width: 700, height: 520))
            host.view.frame = CGRect(x: 0, y: 0, width: 700, height: 520)
            defer { window.orderOut(nil) }

            for _ in 0..<5 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(host.view.bounds.width == 700 && host.view.bounds.height == 520)
            try captureOffscreen(host.view, to: pngDir?.appendingPathComponent("settings-\(name).png"))
        }

        // Light default (collapsed advanced sections)
        try await renderPane("general-light", pane: .general)
        try await renderPane("models-light", pane: .models)
        try await renderPane("voice-light", pane: .voice)
        try await renderPane("privacy-light", pane: .privacy)
        try await renderPane("shortcuts-light", pane: .shortcuts)

        // Light expanded / customized states
        harness.state.followCursor = false
        harness.state.drawingOn = false
        try await renderPane("general-expanded", pane: .general)

        harness.state.status = .unreachable("Mock local brain offline")
        harness.state.brainNote = "Mock local brain offline"
        try await renderPane("models-unreachable", pane: .models)

        harness.state.voiceOn = true
        harness.state.voiceLanguage = "yue"
        harness.state.voiceLocal = true
        try await renderPane("voice-expanded", pane: .voice)

        harness.state.captureMode = .app
        harness.state.privateApp = "Mock Safari"
        harness.state.letModelSeeFreefall = true
        harness.notesStore = ["Mock Safari": ["Keep replies concise."]]
        try await renderPane("privacy-expanded", pane: .privacy)

        harness.state.companion.talk = SystemShortcuts.fallbackTalk
        try await renderPane("shortcuts-custom", pane: .shortcuts)

        // Dark mode spot-checks on merged/primary panes
        try await renderPane("privacy-dark", pane: .privacy, scheme: .dark)
        try await renderPane("models-dark", pane: .models, scheme: .dark)

        // Isolation proof: zero real network, Keychain, System Settings, login items, or pasteboard writes.
        #expect(harness.openSystemSettingsCalls.isEmpty)
        #expect(harness.fetchModelCalls == 0)
        #expect(harness.inspectKeyCalls == 0)
        #expect(harness.saveKeyCalls == 0)
        #expect(harness.loginService.calls.isEmpty)
        #expect(harness.pasteboard.text == nil)
    }

    @Test func settingsInteractiveFlowsAndNegativeValidation() {
        let harness = IsolatedSettingsHarness()
        defer { harness.cleanup() }
        let state = harness.state

        // Pane navigation across all 5 consolidated panes
        for pane in SettingsView.Pane.allCases {
            state.selectSettingsPane(pane)
            #expect(state.settingsPane == pane)
        }

        // Countdown clamping & confirmRisky persistence
        state.countdown = 0
        #expect(state.countdown == 1)
        state.countdown = 15
        #expect(state.countdown == 10)
        state.countdown = 5
        #expect(state.countdown == 5)
        state.confirmRisky = false
        #expect(harness.defaults.object(forKey: "confirmRisky") as? Bool == false)

        // Privacy settings persistence
        state.hidePasswordManagers = false
        state.captureMode = .app
        state.privateApp = "Mock Safari"
        state.letModelSeeFreefall = true
        #expect(harness.defaults.string(forKey: "captureMode") == "app")
        #expect(harness.defaults.string(forKey: "privateApp") == "Mock Safari")
        #expect(harness.defaults.bool(forKey: "seeFreefall") == true)

        // Memory record & clear stay inside temp directory
        state.memory.record(task: "Check Mail")
        #expect(!state.memory.load().isEmpty)
        state.clearMemory()
        #expect(state.memory.load().isEmpty)

        // AppNotesModel mocked CRUD + error expansion
        harness.appNotesModel.refreshChoices()
        #expect(harness.appNotesModel.choices == ["Mock Notes", "Mock Safari"])
        var added = false
        harness.appNotesModel.add(app: "Mock Safari", note: "Keep short") { added = $0 }
        #expect(added)
        #expect(harness.appNotesModel.answer.apps["Mock Safari"] == ["Keep short"])
        harness.appNotesModel.remove(app: "Mock Safari")
        #expect(harness.appNotesModel.answer.apps.isEmpty)
        harness.simulateNotesError = "Mock notes error"
        harness.appNotesModel.refresh()
        #expect(harness.appNotesModel.error == "Mock notes error")
        #expect(SettingsView.shouldExpandAppNotes(appCount: 0, error: harness.appNotesModel.error))

        // LaunchAtLogin fake service (never touches SMAppService)
        #expect(!state.loginItem.isOn)
        #expect(state.loginItem.set(true))
        #expect(state.loginItem.isOn)
        #expect(state.loginItem.set(false))
        #expect(!state.loginItem.isOn)
        #expect(harness.loginService.calls == ["register", "unregister"])

        // KeychainDraft + mock saveKey positive & negative validation
        var draft = KeychainDraft()
        draft.beginReplacement()
        draft.value = "   \t "
        #expect(!draft.canSave)
        #expect(!draft.save { harness.services.saveKey($0, "ANTHROPIC_API_KEY") })
        #expect(harness.saveKeyCalls == 0)

        draft.value = "sk-bad-鑰匙"
        #expect(!draft.canSave)
        #expect(draft.invalidReason != nil)
        #expect(!draft.save { harness.services.saveKey($0, "ANTHROPIC_API_KEY") })
        #expect(harness.saveKeyCalls == 0)

        draft.value = "sk-ant-valid-mock-123"
        #expect(draft.canSave)
        #expect(draft.save { harness.services.saveKey($0, "ANTHROPIC_API_KEY") })
        #expect(harness.saveKeyCalls == 1)
        #expect(harness.keys["ANTHROPIC_API_KEY"] == "sk-ant-valid-mock-123")
    }

    @Test func voicePaneRendersCleanlyWithNoMicrophones() async throws {
        _ = NSApplication.shared
        let defaults = InMemoryDefaults()
        defaults.set("OpenAI", forKey: "provider")
        defaults.set("gpt-6-luna", forKey: "model")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ff-settings-nomic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let state = AppState(
            store: defaults,
            memory: MemoryStore(directory: tempDir),
            loginItem: LaunchAtLogin(service: FakeLoginItemService()),
            microphones: FakeAudioInputs([]),
            mic: FakeMicStream()
        )
        state.chatgptSignIn = .missing
        state.brainReportsDecider = "local"
        state.brainIsRunning = { false }
        state.checkCodexSignIn = { $0() }
        state.readBrainConfig = { nil }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.keyIsSaved = { _ in true }
        state.hasKeychainItem = { _ in false }
        #expect(!state.hasMicrophoneInput)

        var install = SpeechInstall()
        for m in LocalSpeechModel.all { install.status(line: "\(m.id) missing") }
        let notes = AppNotesModel(appPath: "/nonexistent/Freefall.app")
        notes.listRunningApps = { [] }
        notes.ownAppName = { "Freefall" }
        notes.executeOverride = { _ in AppNotes.Answer(ok: true, error: nil, app: nil, apps: [:], enabled: true) }
        let services = SettingsServices(
            fetchModels: { provider, _, _, _ in ModelCatalog.suggestedResult(provider: provider) },
            inspectKey: { _, _, _, _ in KeyCheck.Outcome(verdict: .valid, host: "mock.local") },
            readKey: { _ in nil },
            hasKey: { _ in false },
            saveKey: { _, _ in false },
            listShareableApps: { [] },
            systemVoices: { [] },
            openSystemSettings: { _ in },
            makeMicPermission: { MainActor.assumeIsolated { MicrophonePermission(readStatus: { .authorized }, request: { false }) } },
            makeAppNotes: { notes },
            makeSpeechModels: { SpeechModels(preview: install) },
            autoRefreshSpeechModels: false,
            autoLoadModels: false
        )
        state.selectSettingsPane(.voice)
        let host = NSHostingController(rootView: SettingsView(state: state, services: services).environment(\.colorScheme, .light))
        let window = NSWindow(contentViewController: host)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(CGSize(width: 700, height: 520))
        host.view.frame = CGRect(x: 0, y: 0, width: 700, height: 520)
        defer { window.orderOut(nil) }
        for _ in 0..<5 {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(host.view.bounds.width == 700 && host.view.bounds.height == 520)
        try captureOffscreen(host.view, to: nil)
    }
}
