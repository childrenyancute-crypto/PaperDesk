import SwiftUI

private final class TableViewport: ObservableObject {
    @Published var width: CGFloat = 0
}

/// Each cell is the same selectable native text view used for answer prose.
/// The scroll view only overflows if the minimum column widths cannot fit.
struct AnswerTableView<Cell: View>: View {
    let table: AnswerTable
    let fontSize: CGFloat
    let cell: (String, Bool, NSTextAlignment) -> Cell
    @StateObject private var viewport = TableViewport()

    var body: some View {
        let columns = table.alignments.count
        ScrollView(.horizontal) {
            AnswerGridLayout(columns: columns, viewport: viewport.width) {
                ForEach(table.rows.indices, id: \.self) { row in
                    ForEach(table.alignments.indices, id: \.self) { col in
                        cell(table.rows[row][col], row == 0, alignment(table.alignments[col]))
                            .padding(.horizontal, max(6, fontSize * 0.48))
                            .padding(.vertical, max(5, fontSize * 0.36))
                            .frame(maxHeight: .infinity)
                            .background(row == 0 ? Color.primary.opacity(0.065) : Color.clear)
                            .overlay(alignment: .bottom) {
                                if row + 1 < table.rows.count { Divider() }
                            }
                            .overlay(alignment: .trailing) {
                                if col + 1 < columns { Color(nsColor: .separatorColor).frame(width: 0.5) }
                            }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { floor($0.size.width) } action: { viewport.width = $0 }
        .padding(.vertical, 3)
    }

    private func alignment(_ value: AnswerTable.Alignment) -> NSTextAlignment {
        switch value {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }
}

private struct AnswerGridLayout: Layout {
    let columns: Int
    let viewport: CGFloat

    struct Metrics {
        var widths: [CGFloat]
        var heights: [CGFloat]
        var size: CGSize { CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +)) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let metrics = measure(subviews)
        var y = bounds.minY
        for (row, height) in metrics.heights.enumerated() {
            var x = bounds.minX
            for (col, width) in metrics.widths.enumerated() {
                subviews[row * columns + col].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
        }
    }

    private func measure(_ cells: Subviews) -> Metrics {
        guard columns > 0, cells.count.isMultiple(of: columns) else {
            return Metrics(widths: [], heights: [])
        }
        var widths = Array(repeating: CGFloat.zero, count: columns)
        var desired = widths
        for (index, cell) in cells.enumerated() {
            let col = index % columns
            widths[col] = max(widths[col], ceil(cell.sizeThatFits(.zero).width))
            desired[col] = max(desired[col], ceil(cell.sizeThatFits(.unspecified).width))
        }
        // Short headings and formula-only columns stay compact. Share the
        // remaining space across the prose columns before wrapping their text.
        var extra = max(0, viewport - widths.reduce(0, +))
        let order = widths.indices.sorted { desired[$0] - widths[$0] < desired[$1] - widths[$1] }
        for (index, col) in order.enumerated() {
            let added = min(max(0, desired[col] - widths[col]), floor(extra / CGFloat(columns - index)))
            widths[col] += added
            extra -= added
        }
        var heights = Array(repeating: CGFloat.zero, count: cells.count / columns)
        for (index, cell) in cells.enumerated() {
            let row = index / columns
            let size = cell.sizeThatFits(ProposedViewSize(width: widths[index % columns], height: nil))
            heights[row] = max(heights[row], ceil(size.height))
        }
        return Metrics(widths: widths, heights: heights)
    }
}
