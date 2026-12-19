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
