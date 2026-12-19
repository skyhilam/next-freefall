import FreefallClient
import SwiftUI

/// History: tasks by day, each action with its six clocks
/// (See, Send, Think, Act, App, Check). 780 x 520.
struct HistoryView: View {
    @ObservedObject var state: AppState
    @ViewState var selection: String?
    @ViewState var query = ""
    @ViewState var copiedNote: String? = nil

    func copy(_ text: String) {
        copiedNote = state.pasteboard.write(text) ? "Copied" : "Could not copy"
    }

    static func copyableText(for t: TaskRecord) -> String {
        let modeLabel = t.isDryRun ? "Dry-run preview" : t.mode.capitalized
        var parts = [
            t.title,
            "\(t.state) · \(modeLabel) · \(String(format: "%.1f s", t.duration))",
        ]
        if !t.notes.isEmpty {
            parts.append("")
            parts.append(t.notes.joined(separator: "\n"))
        }
        if !t.steps.isEmpty {
            parts.append("")
            for (i, s) in t.steps.enumerated() {
                parts.append("\(i + 1). \(s.line) — \(s.text) (\(String(format: "%.2f s", s.totalMs / 1000)))")
            }
        }
        return parts.joined(separator: "\n")
    }

    static func copyableLog(for t: TaskRecord) -> String {
        guard !t.steps.isEmpty else { return copyableText(for: t) }
        var lines: [String] = []
        if !t.notes.isEmpty {
            lines.append(contentsOf: t.notes)
            lines.append("")
        }
        lines.append(contentsOf: t.steps.map { "\($0.line)\t\(String(format: "%.2f s", $0.totalMs / 1000))" })
        return lines.joined(separator: "\n")
    }

    var filtered: [TaskRecord] {
        Self.filter(state.tasks, matching: query)
    }

    private static func searchTerm(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func filter(_ tasks: [TaskRecord], matching query: String) -> [TaskRecord] {
        let term = searchTerm(query)
        return term.isEmpty ? tasks : tasks.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    var groups: [(String, [TaskRecord])] {
        let cal = Calendar.current
        var today: [TaskRecord] = [], yesterday: [TaskRecord] = [], earlier: [TaskRecord] = []
        for t in filtered {
            if cal.isDateInToday(t.started) { today.append(t) } else if cal.isDateInYesterday(t.started) { yesterday.append(t) } else { earlier.append(t) }
        }
        return [("Today", today), ("Yesterday", yesterday), ("Earlier", earlier)].filter { !$0.1.isEmpty }
    }

    static func detailTask(from tasks: [TaskRecord], matching query: String, selection: String?) -> TaskRecord? {
        let visible = filter(tasks, matching: query)
        return visible.first { $0.id == selection } ?? visible.first { $0.state != "active" } ?? visible.first
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(groups, id: \.0) { g in
                    Section(g.0) {
                        ForEach(g.1) { t in row(t).tag(t.id) }
                    }
                }
            }
            .searchable(text: $query, placement: .sidebar, prompt: "Search tasks")
            .navigationSplitViewColumnWidth(230)
        } detail: {
            if let t = Self.detailTask(from: state.tasks, matching: query, selection: selection) {
                detail(t)
            } else {
                Text(Self.searchTerm(query).isEmpty ? "No tasks yet" : "No tasks match your search").font(T.body).foregroundStyle(P.ink2)
            }
        }
        .tint(P.canopy)
        .frame(width: 780, height: 520)
        .onAppear {
            if selection == nil { selection = Self.detailTask(from: state.tasks, matching: query, selection: nil)?.id }
        }
        .onChange(of: selection) { _, _ in copiedNote = nil }
    }

    func row(_ t: TaskRecord) -> some View {
        HStack(spacing: 8) {
            StepGlyph(status: t.state == "active" ? .active : t.landed ? .done : .failed,
                      preview: t.state != "active" && t.previewed)
            VStack(alignment: .leading, spacing: 1) {
                Text(t.title).font(T.body).lineLimit(1)
                Text(t.started.formatted(date: .omitted, time: .shortened)).font(T.caption).foregroundStyle(P.ink3)
            }
            Spacer()
            Text(formatDuration(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
        }
        .frame(height: 34)
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy prompt") { copy(t.title) }
            if !t.notes.isEmpty {
                Button("Copy note") { copy(t.notes.joined(separator: "\n")) }
            }
            Button("Copy details") { copy(Self.copyableText(for: t)) }
        }
    }

    func detail(_ t: TaskRecord) -> some View {
        let scale = max(1, t.steps.map(\.totalMs).max() ?? 1)
        let waited = t.steps.compactMap(\.waitedMs).reduce(0, +)
        let noteText = t.notes.joined(separator: "\n")
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t.title).font(T.title).foregroundStyle(P.ink).textSelection(.enabled)
                    Text(meta(t, waited: waited)).font(T.caption).foregroundStyle(P.ink2).textSelection(.enabled)
                }
                if !t.notes.isEmpty {
                    Text(noteText).font(T.body).foregroundStyle(P.ink2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
                        .contextMenu {
                            Button("Copy note") { copy(noteText) }
                        }
                }
                legend
                VStack(spacing: 0) {
                    ForEach(Array(t.steps.enumerated()), id: \.1.id) { i, s in
                        actionRow(i + 1, s, scale: scale)
                        if i < t.steps.count - 1 { Divider().overlay(P.hairline) }
                    }
                }
                HStack(spacing: 8) {
                    Button("Run again") {
                        state.ask(t.title, replay: true)  // never remembered: the title may be model text
                    }.buttonStyle(SecondaryButton())
                    Button("Copy text") { copy(Self.copyableText(for: t)) }.buttonStyle(SecondaryButton())
                    if !t.notes.isEmpty {
                        Button("Copy note") { copy(noteText) }.buttonStyle(SecondaryButton())
                    }
                    Button("Copy log") { copy(Self.copyableLog(for: t)) }.buttonStyle(SecondaryButton())
                    if let copiedNote {
                        Text(copiedNote).font(T.caption).foregroundStyle(P.ink2)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(P.surface)
    }

    static func metaLine(_ t: TaskRecord, day: String, time: String, waited: Double) -> String {
        let modeLabel = t.isDryRun ? "Dry-run preview (nothing executed)" : t.mode.capitalized
        let actionWord = t.isDryRun
            ? (t.steps.count == 1 ? "1 planned action" : "\(t.steps.count) planned actions")
            : (t.steps.count == 1 ? "1 action" : "\(t.steps.count) actions")
        var s = "\(day) \(time) · \(modeLabel) · \(actionWord) · \(String(format: "%.1f s", t.duration))"
        if waited > 0 { s += String(format: ", %.1f s of it waiting for you", waited / 1000) }
        return s
    }

    func meta(_ t: TaskRecord, waited: Double) -> String {
        let cal = Calendar.current
        let day = cal.isDateInToday(t.started) ? "Today" : cal.isDateInYesterday(t.started) ? "Yesterday"
            : t.started.formatted(.dateTime.day().month(.abbreviated))
        return Self.metaLine(t, day: day, time: t.started.formatted(date: .omitted, time: .shortened), waited: waited)
    }

    static let clockNames = ["See", "Send", "Think", "Act", "App", "Check"]
    static let clockColors: [Color] = [P.ink3, P.ink3.opacity(0.5), P.canopy, P.canopyHi.opacity(0.6), P.sky, P.sky.opacity(0.45)]

    var legend: some View {
        HStack(spacing: 12) {
            ForEach(0..<6) { i in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[i]).frame(width: 8, height: 8)
                    Text(Self.clockNames[i]).font(T.caption).foregroundStyle(P.ink2)
                }
            }
            HStack(spacing: 4) {
                Hatch().frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text("Waited for you").font(T.caption).foregroundStyle(P.ink2)
            }
        }
        .accessibilityHidden(true)
    }

    func actionRow(_ n: Int, _ s: Step, scale: Double) -> some View {
        let values = [s.see, s.send, s.think, s.act, s.app, s.check].map { $0 ?? 0 }
        let width: Double = 230
        return HStack(spacing: 10) {
            Text("\(n)").font(T.mono).foregroundStyle(P.ink3).frame(width: 16, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.line).font(T.mono).foregroundStyle(P.ink).lineLimit(3).textSelection(.enabled)
                Text(s.text).font(T.caption).foregroundStyle(P.ink3).lineLimit(3).textSelection(.enabled)
            }
            .frame(width: 170, alignment: .leading)
            Image(systemName: s.ok ? "checkmark" : "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(s.ok ? P.canopy : P.cutaway)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 1) {
                    ForEach(0..<6) { i in
                        let w = max(0, values[i] / scale * width)
                        if w > 0 {
                            if i == 3, let waited = s.waitedMs, waited > 0 {
                                let ww = min(w, waited / scale * width)
                                HStack(spacing: 0) {
                                    RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[3]).frame(width: max(1, w - ww))
                                    Hatch().frame(width: ww).clipShape(RoundedRectangle(cornerRadius: 2))
                                }
                            } else {
                                RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[i]).frame(width: max(1.5, w))
                            }
                        }
                    }
                }
                .frame(width: width, height: 10, alignment: .leading)
                if let waited = s.waitedMs, waited > 0 {
                    Text(String(format: "waited %.1f s for you", waited / 1000)).font(.system(size: 9.5)).foregroundStyle(P.hold)
                }
            }
            .help(zip(Self.clockNames, values).map { "\($0) \(Int($1)) ms" }.joined(separator: "  "))
            Spacer()
            Text(String(format: "%.2f s", s.totalMs / 1000)).font(T.monoStrong.monospacedDigit()).foregroundStyle(P.ink)
                .fixedSize().frame(width: 58, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .contextMenu {
            Button("Copy command") { copy(s.line) }
            Button("Copy detail") { copy(s.text) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Action \(n), \(s.text), \(String(format: "%.1f", s.totalMs / 1000)) seconds: think \(Int(s.think ?? 0)) milliseconds, act \(Int(s.act ?? 0))")
    }
}

/// Amber diagonal stripes for time spent waiting on a confirmation.
struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(P.hold.opacity(0.25)))
            var x: CGFloat = -size.height
            while x < size.width {
                var p = Path()
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                ctx.stroke(p, with: .color(P.hold), lineWidth: 1.6)
                x += 4
            }
        }
    }
}
