import FreefallClient
import SwiftUI

/// History: tasks by day, each action with its six clocks
/// (See, Send, Think, Act, App, Check). 860 x 580.
struct HistoryView: View {
    @ObservedObject var state: AppState
    @ViewState var selection: String?
    @ViewState var query = ""
    @ViewState var copiedNote: String? = nil
    @ViewState private var promptExpanded = false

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
            .navigationSplitViewColumnWidth(250)
        } detail: {
            if let t = Self.detailTask(from: state.tasks, matching: query, selection: selection) {
                detail(t)
            } else {
                Text(Self.searchTerm(query).isEmpty ? "No tasks yet" : "No tasks match your search").font(T.body).foregroundStyle(P.ink2)
            }
        }
        .tint(P.canopy)
        .frame(width: 860, height: 580)
        .onAppear {
            if selection == nil { selection = Self.detailTask(from: state.tasks, matching: query, selection: nil)?.id }
        }
        .onChange(of: selection) { _, _ in
            copiedNote = nil
            promptExpanded = false
        }
    }

    private func outcomeColor(_ outcome: TaskRecord.Outcome) -> Color {
        switch outcome {
        case .done: return P.landed
        case .needsReply, .partial, .unverified: return P.hold
        case .preview: return P.ink2
        case .stopped: return P.cutaway
        case .active: return P.canopy
        }
    }

    func row(_ t: TaskRecord) -> some View {
        let outcome = t.outcome
        return HStack(alignment: .top, spacing: 8) {
            StepGlyph(status: t.state == "active" ? .active : t.landed ? .done : .failed,
                      preview: t.state != "active" && t.previewed)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.displayTitle).font(T.body).lineLimit(2)
                HStack(spacing: 5) {
                    Text(t.started.formatted(date: .omitted, time: .shortened)).font(T.caption).foregroundStyle(P.ink3)
                    if outcome == .stopped || outcome == .unverified || outcome == .preview || outcome == .needsReply || outcome == .partial {
                        Text(t.outcomeLabel)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(outcomeColor(outcome))
                            .padding(.horizontal, 5).padding(.vertical, 0.5)
                            .background(Capsule().fill(outcomeColor(outcome).opacity(0.14)))
                    }
                }
            }
            Spacer(minLength: 4)
            Text(formatDuration(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
        }
        .frame(minHeight: 42)
        .padding(.vertical, 2)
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
        let cleanNotes = t.notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let noteText = cleanNotes.joined(separator: "\n\n")
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t.displayTitle).font(T.title).foregroundStyle(P.ink)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Text(meta(t, waited: waited)).font(T.caption).foregroundStyle(P.ink2).textSelection(.enabled)
                }
                if t.isLongPrompt {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("PROMPT").font(T.caption).tracking(0.6).foregroundStyle(P.ink3)
                            Spacer()
                            Button(promptExpanded ? "Collapse prompt" : "Show full prompt (\(t.title.count) chars)") {
                                promptExpanded.toggle()
                            }
                            .buttonStyle(LinkButton())
                        }
                        if promptExpanded {
                            ScrollView(.vertical) {
                                Text(t.title)
                                    .font(T.callout).foregroundStyle(P.ink2)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 220)
                        } else {
                            Text(t.title)
                                .font(T.callout).foregroundStyle(P.ink2)
                                .lineSpacing(2)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 0.5))
                }
                if !cleanNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("NOTES & OUTCOME").font(T.caption).tracking(0.6).foregroundStyle(P.ink3)
                        ForEach(Array(cleanNotes.enumerated()), id: \.offset) { idx, note in
                            FormattedAnswerView(text: note, accent: outcomeColor(t.outcome), compact: true)
                            if idx < cleanNotes.count - 1 {
                                Divider().overlay(P.hairline)
                            }
                        }
                    }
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
                    if !cleanNotes.isEmpty {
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
        let width: Double = 210
        return HStack(spacing: 10) {
            Text("\(n)").font(T.mono).foregroundStyle(P.ink3).frame(width: 16, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.line).font(T.mono).foregroundStyle(P.ink).lineSpacing(2).lineLimit(4).textSelection(.enabled)
                Text(s.text).font(T.caption).foregroundStyle(P.ink3).lineSpacing(2).lineLimit(4).textSelection(.enabled)
            }
            .frame(width: 230, alignment: .leading)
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
