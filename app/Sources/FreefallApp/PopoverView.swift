import FreefallClient
import FreefallCore
import SwiftUI

/// Menu-bar popover: ask, pick a mode, watch the steps. Width 430.
struct PopoverView: View {
    static let popoverWidth: CGFloat = 430
    static let inputPlaceholder = "Control computer…"
    static func canSubmit(_ draft: String) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ObservedObject var state: AppState
    var openSettings: () -> Void = {}
    var openHistory: () -> Void = {}
    /// The tallest the box may be on the screen it opens on
    /// (`CommandBox.maxHeight`); nil for previews and `--shot` renders.
    var maximumHeight: CGFloat?
    @ViewState private var activityHeight: CGFloat = 0
    @FocusState var askFocused: Bool

    /// The controller for the popover or the floating window. AppKit places
    /// the popover from the view's size when the controller is attached, so
    /// the measured size is set first: a size that changed after placing
    /// pushed the box past the screen edge or under the menu bar (#854, #1007).
    func makeController() -> NSHostingController<PopoverView> {
        let host = NSHostingController(rootView: self)
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)
        return host
    }

    var body: some View {
        let scripted = BrainLaunch.provider(named: state.provider).scripted
        VStack(spacing: 0) {
            header.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            if let note = state.brainNote, state.status != .connected {
                brainProblem(note).padding(.horizontal, 14).padding(.bottom, 10)
            }
            if state.status == .connected && state.label == .paused {
                pausedNotice.padding(.horizontal, 14).padding(.bottom, 10)
            }
            if let offer = state.modelOffer {
                modelOffer(offer).padding(.horizontal, 14).padding(.bottom, 10)
            } else if scripted {
                demoNotice.padding(.horizontal, 14).padding(.bottom, 10)
            }
            askField.padding(.horizontal, 14)
            quickBar.padding(.horizontal, 14).padding(.top, 8).padding(.bottom, state.live ? 4 : 10)
            if state.live {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.liveDetail ?? "Listening and watching")
                        .font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
                    if let heard = state.liveHeard, !heard.isEmpty {
                        Text("Heard: \(heard)")
                            .font(T.caption).foregroundStyle(P.ink).lineLimit(2)
                    }
                    if let replied = state.liveReplied, !replied.isEmpty {
                        Text("Live: \(replied)")
                            .font(T.caption).foregroundStyle(P.ink2).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.bottom, 10)
            }
            if let note = state.talkMovedNote ?? state.shortcutNote {
                shortcutNotice(note, dismissable: state.talkMovedNote != nil).padding(.horizontal, 14).padding(.bottom, 8)
            }
            if let note = state.updateNote {
                updateNotice(note).padding(.horizontal, 14).padding(.bottom, 8)
            }
            if maximumHeight != nil {
                // Its natural height until the screen runs out; then only the
                // answer, the steps and Recent scroll, and the controls stay.
                ScrollView {
                    activity.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { activityHeight = $0 }
                }
                .frame(idealHeight: activityHeight > 0 ? activityHeight : nil,
                       maxHeight: activityHeight > 0 ? activityHeight : nil)
                .scrollBounceBehavior(.basedOnSize)
            } else {
                activity
            }
            if state.status == .connected {
                Divider().overlay(P.hairline)
                sending.padding(.horizontal, 14).padding(.vertical, 7)
            }
            Divider().overlay(P.hairline)
            footer.padding(.horizontal, 14).padding(.vertical, 9)
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(P.surface.opacity(Theme.Accessibility.reduceTransparency ? 1 : 0))
        .onAppear { state.refreshMicrophoneAvailability() }
    }

    private var activity: some View {
        VStack(spacing: 0) {
            if let a = state.answer {
                Divider().overlay(P.hairline)
                answerCard(a).padding(14)
            }
            if let t = state.current {
                Divider().overlay(P.hairline)
                now(t).padding(14)
            }
            if !state.recent.isEmpty {
                Divider().overlay(P.hairline)
                recent.padding(14)
            }
            if state.answer == nil && state.current == nil && state.recent.isEmpty {
                Divider().overlay(P.hairline)
                Text(state.hasMicrophoneInput
                     ? "Type or hold \(state.companion.talk.display). Move mouse or Esc twice to stop."
                     : "Type a command and press Return. Move mouse or Esc twice to stop.")
                    .font(T.caption).foregroundStyle(P.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
    }

    var statusText: (String, Color) {
        switch state.status {
        case .off: return ("Not connected", P.ink3)
        case .connecting: return ("Connecting", P.hold)
        case .unreachable: return ("Not reachable", P.cutaway)
        case .connected:
            let s = state.menuBarActivity.displayLabel
            if s == .waiting, let detail = state.labelDetail, !detail.isEmpty {
                return (detail, s.dot)
            }
            return s == .idle ? ("Ready", P.landed) : (s.word, s.dot)
        }
    }

    /// Why the brain is not there, in plain words, with a retry.
    func brainProblem(_ note: String) -> some View {
        let failed: Bool = { if case .unreachable = state.status { return true }; return false }()
        return HStack(alignment: .top, spacing: 8) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.cutaway)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(note).font(T.callout).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if failed { Button("Retry") { state.connect() }.buttonStyle(LinkButton()) }
        }
        .accessibilityElement(children: .combine)
    }

    /// The selected model cannot do real work (the Demo model, or no key):
    /// say so plainly and offer one click to a model that can.
    func modelOffer(_ offer: ModelChoice.Offer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.hold)
                Text(offer.note).font(T.callout).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                Button(offer.title) {
                    if !state.acceptModelOffer() {
                        state.selectSettingsPane(.models)
                        openSettings()
                    }
                }.buttonStyle(PrimaryButton())
                if offer.provider != nil {
                    Button("Other models") {
                        state.selectSettingsPane(.models)
                        openSettings()
                    }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hold.opacity(0.6), lineWidth: 1))
        .onAppear { if state.chatgptSignIn == .unchecked { state.checkChatGPTPlan() } }
    }

    /// What streams, and to whom, while connected.
    var sending: some View {
        HStack(spacing: 6) {
            Circle().fill(P.canopy).frame(width: 6, height: 6)
            Text(state.sendingText).font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
            Spacer(minLength: 0)
        }
        .help(state.sendingText)
        .accessibilityElement(children: .combine)
    }

    var demoNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye").font(.system(size: 10, weight: .semibold)).foregroundStyle(P.ink2)
            Text("Demo (Dry-run): plans and clicks nothing.")
                .font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    var pausedNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "pause.circle.fill").font(.system(size: 11)).foregroundStyle(P.hold).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.pausedHandoffSummary)
                    .font(T.callout).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                Text("Type a follow-up, a new command, or click Resume.")
                    .font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Resume") { state.resumeFromPause() }.buttonStyle(LinkButton())
        }
        .accessibilityElement(children: .contain)
    }

    var header: some View {
        HStack(spacing: 8) {
            DropMark(size: 16)
            Text("Freefall").font(T.headline).foregroundStyle(P.ink)
            Spacer()
            HStack(spacing: 5) {
                Circle().fill(statusText.1).frame(width: 6, height: 6)
                Text(statusText.0).font(T.caption).foregroundStyle(P.ink2)
            }
            .accessibilityElement(children: .combine)
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.system(size: 13)).foregroundStyle(P.ink2).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
        }
    }

    var askField: some View {
        let isMultiline = state.draft.contains("\n") || state.draft.count > 120
        let lineCount = max(1, state.draft.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: isMultiline ? .top : .center, spacing: 8) {
                Button { state.listening ? state.stopListening() : state.startListening() } label: {
                    ZStack {
                        Circle().fill(state.hasMicrophoneInput && state.listening ? P.canopy : Color.clear)
                        Circle().stroke(state.hasMicrophoneInput ? (state.listening ? Color.clear : P.canopy) : P.hairlineStrong, lineWidth: 1.2)
                        Image(systemName: state.hasMicrophoneInput ? "mic.fill" : "mic.slash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(state.hasMicrophoneInput ? (state.listening ? .white : P.canopy) : P.ink3)
                    }
                    .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.hasMicrophoneInput ? (state.listening ? "Stop listening" : "Talk") : "Microphone unavailable")
                .help(state.hasMicrophoneInput ? "Talk: hold \(state.companion.talk.display)" : "No microphone connected — type your instruction instead")
                TextField(Self.inputPlaceholder, text: $state.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(T.body)
                    .foregroundStyle(P.ink)
                    .lineLimit(1...5)
                    .focused($askFocused)
                    .onSubmit { state.ask(state.draft) }
                if Self.canSubmit(state.draft) {
                    Button { state.ask(state.draft) } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(P.canopy)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Send")
                    .help("Send instruction (Return)")
                    .padding(.top, isMultiline ? 5 : 0)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.field).fill(P.surfaceSunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field).stroke(askFocused ? P.canopy.opacity(0.6) : P.hairline, lineWidth: askFocused ? 1.5 : 0.5))
            if isMultiline {
                Text("Multiline draft · \(lineCount) \(lineCount == 1 ? "line" : "lines") · \(state.draft.count) chars")
                    .font(T.caption).foregroundStyle(P.ink3)
                    .padding(.leading, 4)
            }
        }
    }

    /// Single compact row under the command box: talk shortcut and Live toggle, or honest missing-mic hint.
    var quickBar: some View {
        Group {
            if state.hasMicrophoneInput {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Text("Hold").font(T.caption).foregroundStyle(P.ink2)
                        Keycap(text: state.companion.talk.display)
                        Text("to talk").font(T.caption).foregroundStyle(P.ink2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Talk shortcut: hold \(state.companion.talk.words), from any app")
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Circle().fill(state.live ? P.canopy : P.ink3).frame(width: 6, height: 6)
                        Text("Live").font(T.caption).foregroundStyle(P.ink2)
                        Toggle("", isOn: Binding(get: { state.live }, set: { state.setLive($0) }))
                            .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                            .accessibilityLabel("Live mode")
                            .help("Talk while it watches and acts")
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash").font(.system(size: 10)).foregroundStyle(P.ink3)
                    Text("No microphone detected — type instructions above")
                        .font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// Under the quick bar: the shortcut was changed for this Mac, or the
    /// chosen one is held by macOS or another app (also in Settings > Shortcuts).
    func shortcutNotice(_ note: String, dismissable: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "keyboard").font(.system(size: 10)).foregroundStyle(P.hold)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if dismissable {
                Button("OK") { state.talkMovedNote = nil }.buttonStyle(LinkButton())
            } else {
                Button("Change") {
                    state.selectSettingsPane(.shortcuts)
                    openSettings()
                }.buttonStyle(LinkButton())
            }
        }
    }

    /// The opt-in daily check found a newer release: it only tells, the user downloads.
    func updateNotice(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.down.circle").font(.system(size: 10)).foregroundStyle(P.sky)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Download…") { state.openUpdate() }.buttonStyle(LinkButton())
            Button("Later") { state.updateNote = nil }.buttonStyle(LinkButton())
        }
        .accessibilityElement(children: .contain)
    }

    /// The latest answer in words: formatted, scrollable when long, with actions pinned.
    func answerCard(_ text: String) -> some View {
        let accent = state.answerIsProblem ? P.cutaway : P.canopy
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 6.5, height: 6.5)
                Text(state.answerIsProblem ? "NEEDS ATTENTION" : "ANSWER")
                    .font(T.caption).tracking(0.6).foregroundStyle(P.ink2)
                Spacer()
                Button("Dismiss") { state.answer = nil }.buttonStyle(LinkButton())
            }
            ViewThatFits(in: .vertical) {
                FormattedAnswerView(text: text, accent: accent, compact: true)
                ScrollView(.vertical) {
                    FormattedAnswerView(text: text, accent: accent, compact: true)
                        .padding(.trailing, 4)
                }
            }
            .frame(maxHeight: 260)
            HStack(spacing: 8) {
                Button("Copy") { state.copyAnswer() }.buttonStyle(SecondaryButton())
                if !state.answerIsProblem {  // an error is for reading, never for typing into an app
                    Button("Insert") { state.insertAnswer() }.buttonStyle(SecondaryButton())
                        .help("Types the answer into the field you were in, through the safety checks, in the current mode.")
                } else {
                    Button("Copy a report") { state.copyReport() }.buttonStyle(SecondaryButton())
                        .help(DiagnosticReport.contents)
                }
                Spacer()
                if let note = state.answerNote { Text(note).font(T.caption).foregroundStyle(P.ink2) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
    }

    func now(_ t: TaskRecord) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(text: "Now")
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 8) {
                        Text(t.displayTitle).font(T.headline).foregroundStyle(P.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Text(elapsed(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                        Button { state.stop() } label: {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5).fill(P.cutaway).frame(width: 7, height: 7)
                                Text("Stop").font(T.label).foregroundStyle(P.ink)
                            }
                            .padding(.horizontal, 7).frame(height: 22)
                            .background(Capsule().fill(P.surface))
                            .overlay(Capsule().stroke(P.hairlineStrong, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop task")
                    }
                    .padding(.bottom, 6)
                    HStack(spacing: 6) {
                        Circle().fill(statusText.1).frame(width: 6, height: 6)
                        Text(statusText.0).font(T.caption).foregroundStyle(P.ink)
                        if t.completedStepCount > 0 {
                            Text("· \(t.completedStepCount) \(t.completedStepCount == 1 ? "step" : "steps") done")
                                .font(T.caption).foregroundStyle(P.ink2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, t.latestNote != nil ? 4 : 6)
                    if let note = t.latestNote {
                        Text(note)
                            .font(T.callout).foregroundStyle(P.ink2)
                            .lineSpacing(2)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.bottom, 6)
                    }
                    if !BrainLaunch.provider(named: state.provider).scripted {
                        Text("Move mouse or Esc twice to stop")
                            .font(T.caption).foregroundStyle(P.ink3)
                            .padding(.bottom, 6)
                    }
                    PendingConfirmRow(model: state.overlay.model)
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(P.hairlineStrong).frame(width: 1).padding(.leading, 7.5).padding(.vertical, 8)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(t.steps) { s in
                                stepRow(s, time: ctx.date.timeIntervalSinceReferenceDate)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
                .animation(Theme.Motion.soft, value: t.steps)
            }
        }
    }

    func stepRow(_ s: Step, time: Double) -> some View {
        HStack(alignment: .top, spacing: 8) {
            StepGlyph(status: s.status, time: time).background(Circle().fill(P.surfaceSunken)).padding(.top, 1)
            Text(s.text).font(s.status == .active || s.status == .waiting ? T.headline : T.body)
                .foregroundStyle(s.status == .todo ? P.ink3 : P.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            if s.status == .waiting {
                Text("in \(state.countdown) s").font(T.mono).foregroundStyle(P.hold)
            } else if s.totalMs > 0 {
                Text(String(format: "%.1f s", s.totalMs / 1000)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
            }
        }
        .frame(minHeight: 24)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(s.status.rawValue), \(String(format: "%.1f", s.totalMs / 1000)) seconds")
    }

    private func badgeColor(for outcome: TaskRecord.Outcome) -> Color {
        switch outcome {
        case .done: return P.landed
        case .needsReply, .partial, .unverified: return P.hold
        case .preview: return P.ink2
        case .stopped: return P.cutaway
        case .active: return P.canopy
        }
    }

    var recent: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(text: "Recent")
            ForEach(state.recent) { t in
                let outcome = t.outcome
                let color = badgeColor(for: outcome)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        StepGlyph(status: t.landed ? .done : .failed, preview: t.previewed)
                        Text(t.displayTitle).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(t.outcomeLabel)
                            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(color)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(color.opacity(0.14)))
                        Text(formatDuration(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
                        Text(ago(t.started)).font(T.caption).foregroundStyle(P.ink3).frame(width: 30, alignment: .trailing)
                    }
                    .frame(minHeight: 24)
                    if let note = t.latestNote {
                        Text(note)
                            .font(T.caption).foregroundStyle(P.ink2)
                            .lineSpacing(2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 24)
                    }
                }
                .contextMenu {
                    Button("Copy prompt") { _ = state.pasteboard.write(t.title) }
                    if !t.notes.isEmpty {
                        Button("Copy note") { _ = state.pasteboard.write(t.notes.joined(separator: "\n")) }
                    }
                    Button("Copy details") { _ = state.pasteboard.write(HistoryView.copyableText(for: t)) }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    var footer: some View {
        HStack(spacing: 14) {
            Button("History", action: openHistory).buttonStyle(LinkButton())
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(LinkButton())
        }
    }

    func elapsed(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    func ago(_ d: Date) -> String {
        let s = Date().timeIntervalSince(d)
        if s < 3600 { return "\(max(1, Int(s / 60))) m" }
        if s < 86400 { return "\(Int(s / 3600)) h" }
        let f = DateFormatter()
        f.dateFormat = "EEE"
        return f.string(from: d)
    }
}

struct PendingConfirmRow: View {
    @ObservedObject var model: BuddyModel
    var body: some View {
        if let c = model.confirm {
            let secs = Int(c.remaining(at: BuddyModel.now).rounded(.up))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().stroke(P.hold, lineWidth: 2).frame(width: 12, height: 12)
                    Text("Confirm in \(secs) s").font(T.label).foregroundStyle(P.hold)
                    Spacer()
                    Button("Cancel") { model.answerConfirm(false) }.buttonStyle(SecondaryButton())
                    Button("Now") { model.answerConfirm(true, source: ConfirmPill.buttonSource()) }
                        .buttonStyle(PrimaryButton())
                }
                Text(ConfirmPill.displaySummary(c.summary, limit: 96))
                    .font(T.mono).foregroundStyle(P.ink).lineLimit(2)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.segment).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.segment).stroke(P.hold.opacity(0.6), lineWidth: 1))
            .padding(.bottom, 6)
        }
    }
}
