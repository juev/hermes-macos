import HermesCore
import SwiftUI

public struct SubagentCards: View {
    private let cards: [Subagent]

    public init(_ cards: [Subagent]) {
        self.cards = cards
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxHeight: 120, alignment: .top)
        .padding(.horizontal, Theme.Metrics.contentPadding)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(cards) { card in
                let detail = [card.status, card.tool].compactMap { $0 }.joined(separator: " · ")
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: card.goal)
                        .font(Theme.Fonts.sessionTitle)
                    Text(verbatim: detail)
                        .font(Theme.Fonts.toolContext)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(Text(verbatim: card.goal + "\n" + detail))
            }
        }
        .padding(.vertical, 6)
    }
}
