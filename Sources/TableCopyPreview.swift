import SwiftUI

/// The selected cells as a small grid to check and correct. Coordinates refer to source rows, so adding an earlier row
/// never moves the caret to a different value.
struct TableCopyPreview: View {
    let model: PanelModel
    @Binding var focused: Bool
    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }
    private static let rowHeight: CGFloat = 19
    @FocusState private var cell: Cell?

    var body: some View {
        let rows = model.previewRowIndices
        let columns = model.previewColumnIndices
        Group {
            if let table = model.selectedTable, !columns.isEmpty, !rows.isEmpty {
                GeometryReader { proxy in
                    let width = max(90, (proxy.size.width - 8) / CGFloat(columns.count))
                    ScrollView([.horizontal, .vertical]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(rows, id: \.self) { row in
                                HStack(spacing: 0) {
                                    ForEach(columns, id: \.self) { field(row: row, column: $0, in: table, width: width) }
                                }
                                .overlay(alignment: .bottom) {
                                    if row != rows.last { GlassLine().allowsHitTesting(false) }
                                }
                            }
                        }
                        .padding(4)
                    }
                    // Always shown, as a mouse makes macOS do, scroll bars would cover a row and a column of a grid this small.
                    .scrollIndicators(.never)
                }
            }
        }
        .modifier(ReaderBox(isEditing: false))
        .onChange(of: cell) { _, value in focused = value != nil }
        .onDisappear { focused = false }
    }

    private func field(row: Int, column: Int, in table: DocumentTable, width: CGFloat) -> some View {
        let position = Cell(row: row, column: column)
        // The picture shows something here that the reader found no text in. It says so until something is typed.
        let unread = model.isTableCellUnread(row: row, column: column) && model.tableCellText(row: row, column: column).isEmpty
        return TextField(unread ? "Not read" : "", text: Binding(
            get: { model.tableCellText(row: row, column: column) },
            set: { [image = model.result?.image] value in
                guard model.result?.image === image, model.selectedTable?.id == table.id else { return }
                model.editTableCell(row: row, column: column, text: value)
            }))
        .accessibilityLabel(unread ? Text("Row \(row + 1), column \(column + 1), not read") : Text("Row \(row + 1), column \(column + 1)"))
        .accessibilityIdentifier("tableCell-\(row)-\(column)")
        .textFieldStyle(.plain)
        .writingToolsBehavior(.disabled)
        .focused($cell, equals: position)
        // A table's first row names its columns.
        .font(.system(size: 12, weight: row == 0 ? .semibold : .regular).monospacedDigit())
        .foregroundStyle(Glass.ink)
        .padding(.horizontal, 8)
        .frame(width: width, height: Self.rowHeight, alignment: .leading)
        .overlay {
            if cell == position { RoundedRectangle(cornerRadius: 4).strokeBorder(.tint, lineWidth: 1.5).allowsHitTesting(false) }
        }
    }
}
