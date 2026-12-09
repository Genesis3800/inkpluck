import SwiftUI

/// A keyboard and VoiceOver alternative to dragging. The menu occupies the table's existing hint line.
struct TableRowMenu: View {
    let model: PanelModel

    var body: some View {
        Menu("Choose Rows") {
            ForEach(Array(model.tables.enumerated()), id: \.element.id) { index, table in
                if model.tables.count == 1 {
                    rows(in: table)
                } else {
                    Menu("Table \(index + 1)") { rows(in: table) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("chooseTableRows")
        .help("Choose rows here, or drag across the screenshot. Command-drag to add rows.")
    }

    private func rows(in table: DocumentTable) -> some View {
        ForEach(table.rows.indices, id: \.self) { row in
            let summary = table.rows[row].first { !$0.isEmpty }?.prefix(45) ?? ""
            Toggle("Row \(row + 1)  \(summary)", isOn: Binding(
                get: { model.tableSelection?.tableID == table.id && model.tableSelection?.rows.contains(row) == true },
                set: { model.setTableRow(row, in: table.id, selected: $0) }
            ))
        }
    }
}

/// An editable rectangular grid in the existing preview area. Coordinates refer to
/// source rows, so adding an earlier row never moves the caret to a different value.
struct TableCopyPreview: View {
    let model: PanelModel
    @Binding var focused: Bool
    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }
    @FocusState private var cell: Cell?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let rows = model.previewRowIndices
        if let table = model.selectedTable, let columns = table.rows.first?.indices, !rows.isEmpty {
            GeometryReader { proxy in
                let width = max(90, (proxy.size.width - 2) / CGFloat(max(1, columns.count)))
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows, id: \.self) { row in
                            HStack(spacing: 0) {
                                ForEach(columns, id: \.self) { column in
                                    let position = Cell(row: row, column: column)
                                    TextField("", text: Binding(
                                        get: { model.tableCellText(row: row, column: column) },
                                        set: { [image = model.result?.image] value in
                                            guard model.result?.image === image, model.selectedTable?.id == table.id else { return }
                                            model.editTableCell(row: row, column: column, text: value)
                                        }))
                                    .accessibilityLabel("Row \(row + 1), column \(column + 1)")
                                    .accessibilityIdentifier("tableCell-\(row)-\(column)")
                                    .textFieldStyle(.plain)
                                    .focused($cell, equals: position)
                                    .fontWeight(row == 0 && model.includesTableHeaders ? .semibold : .regular)
                                    .padding(.horizontal, 7)
                                    .frame(width: width, height: 25, alignment: .leading)
                                    .overlay(alignment: .trailing) {
                                        Rectangle().fill(.separator).frame(width: 1 / displayScale).allowsHitTesting(false)
                                    }
                                    .overlay(alignment: .bottom) {
                                        Rectangle().fill(.separator).frame(height: 1 / displayScale).allowsHitTesting(false)
                                    }
                                    .overlay {
                                        if cell == position {
                                            Rectangle().strokeBorder(.tint, lineWidth: 2).allowsHitTesting(false)
                                        }
                                    }
                                }
                            }
                            .background(row == 0 && model.includesTableHeaders ? PanelPalette.sidebar : PanelPalette.field)
                        }
                    }
                    .padding(1)
                }
            }
            .frame(height: CGFloat(min(4, rows.count) * 25 + 3))
            .background(PanelPalette.field)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.separator).allowsHitTesting(false) }
            .onChange(of: cell) { _, value in focused = value != nil }
            .onDisappear { focused = false }
        } else {
            Text("Drag across rows in the image")
                .foregroundStyle(PanelPalette.secondaryText)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.separator) }
        }
    }
}
