import FreefallClient
import FreefallCore
import SwiftUI

/// Structured, readable renderer for markdown-like answers and checkpoint notes.
/// Uses `AnswerBlock.parse(_:)` and strips all links so untrusted model text
/// never opens a URL on click.
struct FormattedAnswerView: View {
    let text: String
    var accent: Color = P.canopy
    var compact: Bool = false

    static func attributed(_ raw: String) -> AttributedString {
        var md = (try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(raw)
        let linked = md.runs.filter { $0.link != nil }.map(\.range)
        for range in linked {
            md[range].link = nil
        }
        return md
    }

    private func inline(_ raw: String) -> Text {
        Text(Self.attributed(raw))
    }

    private var bodyFont: Font {
        compact ? T.callout : T.body
    }

    var body: some View {
        let blocks = AnswerBlock.parse(text)
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                row(for: block)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func row(for block: AnswerBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            inline(content)
                .font(.system(size: level == 1 ? (compact ? 13.5 : 15) : (compact ? 12.5 : 13.5), weight: .semibold))
                .foregroundStyle(P.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        case .paragraph(let content):
            inline(content)
                .font(bodyFont)
                .foregroundStyle(P.ink)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case .bullet(let content):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 4.5, height: 4.5)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1.5 }
                inline(content)
                    .font(bodyFont)
                    .foregroundStyle(P.ink)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .numbered(let number, let content):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(number)")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(accent))
                inline(content)
                    .font(bodyFont)
                    .foregroundStyle(P.ink)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .code(let content):
            ScrollView(.horizontal, showsIndicators: true) {
                Text(content)
                    .font(T.mono)
                    .foregroundStyle(P.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(P.hairline, lineWidth: 0.5))
        case .rule:
            Divider().overlay(P.hairline)
        }
    }
}
