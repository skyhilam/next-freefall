import Foundation
import Testing
@testable import FreefallApp

@Test func historyDetailIgnoresASelectionHiddenBySearch() {
    let date = Date(timeIntervalSince1970: 0)
    let unrelated = TaskRecord(id: "1", title: "Shopping", state: "done", started: date, mode: "dryRun")
    let matching = TaskRecord(id: "2", title: "Draft notes", state: "done", started: date, mode: "dryRun")

    #expect(HistoryView.detailTask(from: [unrelated, matching], matching: "NOTES", selection: unrelated.id)?.id == matching.id)
    #expect(HistoryView.detailTask(from: [unrelated], matching: "notes", selection: unrelated.id) == nil)
    #expect(HistoryView.detailTask(from: [unrelated, matching], matching: "", selection: unrelated.id)?.id == unrelated.id)
}

@Test func historySearchIgnoresLeadingAndTrailingWhitespace() {
    let date = Date(timeIntervalSince1970: 0)
    let unrelated = TaskRecord(id: "1", title: "Shopping", state: "done", started: date, mode: "dryRun")
    let matching = TaskRecord(id: "2", title: "Draft notes", state: "done", started: date, mode: "dryRun")
    let tasks = [unrelated, matching]

    #expect(HistoryView.filter(tasks, matching: "  draft notes\n") == [matching])
    #expect(HistoryView.detailTask(from: tasks, matching: "\t \n", selection: unrelated.id)?.id == unrelated.id)
    #expect(HistoryView.filter(tasks, matching: "draft  notes").isEmpty)
}

@Test func dryRunRecordsArePreviewedNeverLanded() {
    let date = Date(timeIntervalSince1970: 0)
    let dryDone = TaskRecord(id: "1", title: "Preview", state: "done", started: date, ended: date.addingTimeInterval(2),
                             mode: "dry-run", steps: [Step(id: "c1", line: "type \"x\"", text: "Typed \"x\"", status: .done)])
    let bgDone = TaskRecord(id: "2", title: "Live", state: "done", started: date, ended: date.addingTimeInterval(2),
                            mode: "background", steps: [Step(id: "c2", line: "click 1 1", text: "Clicked", status: .done)])
    let dryStopped = TaskRecord(id: "3", title: "Stopped", state: "stopped", started: date, ended: date, mode: "dry-run")

    #expect(dryDone.previewed && !dryDone.landed)
    #expect(bgDone.landed && !bgDone.previewed)
    #expect(!dryStopped.previewed && !dryStopped.landed)

    let dryMeta = HistoryView.metaLine(dryDone, day: "Today", time: "21:00", waited: 0)
    #expect(dryMeta.contains("Dry-run preview (nothing executed)"))
    #expect(dryMeta.contains("1 planned action"))

    let bgMeta = HistoryView.metaLine(bgDone, day: "Today", time: "21:00", waited: 0)
    #expect(bgMeta.contains("Background"))
    #expect(bgMeta.contains("1 action"))
}

@MainActor
@Test func appStateLaunchesDirectlyInDriveEvenAfterLegacyGuidePreference() {
    let suite = "ai.freefall.app.drive-default-tests"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    defer { d.removePersistentDomain(forName: suite) }

    d.set("guide", forKey: "mode")
    d.set(false, forKey: "driveConsent")
    d.set("OpenAI", forKey: "provider")
    d.set("gpt-6.3-astra", forKey: "model")

    let state = AppState(store: d)
    #expect(state.mode == .drive)
    #expect(state.driveConsent)
    #expect(state.effectiveMode == .drive)
    #expect(d.string(forKey: "mode") == "drive")
    #expect(d.bool(forKey: "driveConsent"))

    state.provider = "Demo"
    #expect(state.effectiveMode == .dryRun)
}

@Test func historyCopyHelpersIncludeTitleNotesAndStepsAndNeverReturnEmpty() {
    let date = Date(timeIntervalSince1970: 0)
    let stopped = TaskRecord(
        id: "1",
        title: "Open screenshot",
        state: "stopped",
        started: date,
        ended: date.addingTimeInterval(0.3),
        mode: "drive",
        notes: ["Stopped: mouse or keyboard input detected (Drive takeover)."]
    )
    let stoppedText = HistoryView.copyableText(for: stopped)
    let stoppedLog = HistoryView.copyableLog(for: stopped)
    #expect(stoppedText.contains("Open screenshot"))
    #expect(stoppedText.contains("Drive takeover"))
    #expect(stoppedLog.contains("Open screenshot"))
    #expect(stoppedLog.contains("Drive takeover"))
    #expect(!stoppedLog.isEmpty)

    let withSteps = TaskRecord(
        id: "2",
        title: "Check Downloads",
        state: "done",
        started: date,
        ended: date.addingTimeInterval(12.5),
        mode: "drive",
        notes: ["Checking screenshot."],
        steps: [
            Step(id: "c1", line: "open \"Downloads\"", text: "Opened Downloads", status: .done, act: 11090),
            Step(id: "c2", line: "say \"Checking\"", text: "Said \"Checking\"", status: .done, think: 1490),
        ]
    )
    let fullText = HistoryView.copyableText(for: withSteps)
    let fullLog = HistoryView.copyableLog(for: withSteps)
    #expect(fullText.contains("Check Downloads"))
    #expect(fullText.contains("Checking screenshot."))
    #expect(fullText.contains("open \"Downloads\""))
    #expect(fullText.contains("Opened Downloads"))
    #expect(fullLog.contains("Checking screenshot."))
    #expect(fullLog.contains("open \"Downloads\"\t11.09 s"))
    #expect(fullLog.contains("say \"Checking\"\t1.49 s"))
}

@MainActor
@Test func resumeFromPauseReturnsPausedLabelToIdle() {
    let suite = "ai.freefall.app.resume-pause-tests"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    defer { d.removePersistentDomain(forName: suite) }

    let state = AppState(store: d)
    state.label = .paused
    state.resumeFromPause()
    #expect(state.label == .idle)
}

@MainActor
@Test func pointerToleranceDefaultsToAssistiveAndStepSummaryShowsErrors() {
    let suite = "ai.freefall.app.autonomy-defaults-tests"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    defer { d.removePersistentDomain(forName: suite) }

    let unsetState = AppState(store: d)
    #expect(unsetState.pointerTolerance == .assistive)
    #expect(d.string(forKey: "pointerTolerance") == "assistive")

    d.set("standard", forKey: "pointerTolerance")
    let legacyStandard = AppState(store: d)
    #expect(legacyStandard.pointerTolerance == .assistive)
    #expect(d.string(forKey: "pointerTolerance") == "assistive")

    d.set("sensitive", forKey: "pointerTolerance")
    let legacySensitive = AppState(store: d)
    #expect(legacySensitive.pointerTolerance == .assistive)
    #expect(d.string(forKey: "pointerTolerance") == "assistive")

    #expect(Step.summary(for: "double 435 385", ok: false, error: "stale_target") == "Double-clicked (stale_target)")
    #expect(Step.summary(for: "double 435 385", ok: true, error: nil) == "Double-clicked")
    #expect(Step.summary(for: "double 435 385", ok: false, error: "  ") == "Double-clicked")
}
