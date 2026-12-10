import SwiftUI

struct TableModeControl: View {
    let model: PanelModel
    @State private var showsHelp = false
    private let hint: LocalizedStringKey = "Drag to select cells. Copy them into Excel or Numbers."

    var body: some View {
        HStack(spacing: 2) {
            Button { showsHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
                    .font(.caption)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("About cell selection")
            .accessibilityIdentifier("cellSelectionHelp")
            .help(hint)
            .popover(isPresented: $showsHelp) {
                Text(hint).frame(width: 185, alignment: .leading).padding(10)
            }

            Button("Select Cells", action: model.toggleCellSelection)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(model.isSelectingCells ? .accentColor : nil)
                .overlay {
                    if model.isSelectingCells {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Color.accentColor.opacity(0.6))
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityAddTraits(model.isSelectingCells ? .isSelected : [])
                .accessibilityIdentifier("selectTableCells")
                .help(model.isSelectingCells ? "Return to text selection" : "Select a range of table cells")
        }
    }
}

/// The same range operations as a drag, available to keyboard and VoiceOver users.
struct TableRangeButton: View {
    let model: PanelModel
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 3) {
                if model.canCopyTable {
                    Text("\(model.previewRowIndices.count) × \(model.previewColumnIndices.count) cells")
                        .monospacedDigit()
                } else {
                    Text("Choose Cells")
                }
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Choose Cells")
        .accessibilityIdentifier("chooseTableCells")
        .help("Choose a range, or ⌘-drag across the same columns to add cells.")
        .onChange(of: model.result.map { ObjectIdentifier($0.image) }) { isOpen = false }
        .popover(isPresented: $isOpen) {
            if let current = model.selectedTable {
                TableRangeChooser(model: model, current: current) { isOpen = false }
            }
        }
    }
}

private struct TableRangeChooser: View {
    let model: PanelModel
    let close: () -> Void
    @State private var tableID: String
    @State private var fromRow: Int
    @State private var throughRow: Int
    @State private var fromColumn: Int
    @State private var throughColumn: Int

    init(model: PanelModel, current: DocumentTable, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _tableID = State(initialValue: current.id)
        let band = IndexSet(model.tableSelection?.rows ?? []).rangeView.first
        _fromRow = State(initialValue: band?.lowerBound ?? 0)
        _throughRow = State(initialValue: band.map { $0.upperBound - 1 } ?? 0)
        _fromColumn = State(initialValue: model.selectedColumnRange?.lowerBound ?? 0)
        _throughColumn = State(initialValue: model.selectedColumnRange?.upperBound ?? 0)
    }

    var body: some View {
        if let table = model.tables.first(where: { $0.id == tableID }), let firstRow = table.rows.first {
            let rows = min(fromRow, throughRow)...max(fromRow, throughRow)
            let columns = min(fromColumn, throughColumn)...max(fromColumn, throughColumn)
            let aligned = model.tableSelection?.tableID == tableID && columns == model.selectedColumnRange
            VStack(alignment: .leading, spacing: 10) {
                if model.tables.count > 1 {
                    Picker("Table", selection: $tableID) {
                        ForEach(Array(model.tables.enumerated()), id: \.element.id) { index, table in
                            Text("Table \(index + 1)").tag(table.id)
                        }
                    }
                    .onChange(of: tableID) {
                        fromRow = 0
                        throughRow = 0
                        fromColumn = 0
                        throughColumn = 0
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text("Row")
                        Text("Column")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    GridRow {
                        Text("From")
                        RangeIndexPicker(label: "First row", indices: table.rows.indices, value: $fromRow)
                        RangeIndexPicker(label: "First column", indices: firstRow.indices, value: $fromColumn)
                    }
                    GridRow {
                        Text("Through")
                        RangeIndexPicker(label: "Last row", indices: table.rows.indices, value: $throughRow)
                        RangeIndexPicker(label: "Last column", indices: firstRow.indices, value: $throughColumn)
                    }
                }
                Divider()
                HStack {
                    if model.canCopyTable {
                        Button("Remove") {
                            model.removeCells(tableID: tableID, rows: rows, columns: columns)
                            close()
                        }
                        .disabled(!aligned || !rows.allSatisfy { model.tableSelection?.rows.contains($0) == true })
                        Spacer(minLength: 3)
                        Button("Add") {
                            model.commitCells(tableID: tableID, rows: rows, columns: columns, additive: true)
                            close()
                        }
                        .disabled(!aligned)
                        .help("Add rows with the same columns as the current selection.")
                    } else {
                        Spacer()
                    }
                    Button("Select") {
                        model.commitCells(tableID: tableID, rows: rows, columns: columns, additive: false)
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.small)
            .padding(12)
        }
    }
}

private struct RangeIndexPicker: View {
    let label: LocalizedStringKey
    let indices: Range<Int>
    @Binding var value: Int

    var body: some View {
        Picker(label, selection: $value) {
            ForEach(indices, id: \.self) { index in Text("\(index + 1)").tag(index) }
        }
        .labelsHidden()
        .frame(minWidth: 60)
    }
}
