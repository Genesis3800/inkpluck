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

/// Words or Table. Drags in the picture move it by themselves, and it works by hand too.
struct WordsTableSwitch: View {
    let model: PanelModel

    var body: some View {
        HStack(spacing: 0) {
            part("Words", isOn: !model.isSelectingCells, id: "selectWords") {
                if model.isSelectingCells { model.toggleCellSelection() }
            }
            part("Table", isOn: model.isSelectingCells, id: "selectTable", action: model.selectTable)
        }
        .padding(2)
        .background(Glass.button, in: Capsule())
        .fixedSize()
    }

    private func part(_ name: LocalizedStringKey, isOn: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // The bolder name sets the width, so the switch keeps its size.
            Text(name).fontWeight(.semibold).hidden()
                .overlay { Text(name).fontWeight(isOn ? .semibold : .medium) }
                .font(.system(size: 12))
                .foregroundStyle(Glass.ink)
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background {
                    if isOn {
                        Capsule().fill(Glass.segment).strokeBorder(Glass.line, lineWidth: 0.5)
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// How many cells are selected. It opens the same range operations as a drag, for keyboard and VoiceOver users.
struct TableRangeButton: View {
    let model: PanelModel
    @State private var isOpen = false
    @State private var hovering = false

    private var size: String {
        let rows = model.previewRowIndices.count, columns = model.previewColumnIndices.count
        return (rows == 1 ? "1 row, " : "\(rows) rows, ") + (columns == 1 ? "1 column" : "\(columns) columns")
    }

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            Text(model.canCopyTable ? size : "Choose Cells")
                .font(.system(size: 12))
                .overlay(alignment: .trailing) {
                    if hovering || isOpen { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).offset(x: 12) }
                }
                .foregroundStyle(Glass.quietInk)
                .frame(height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Choose Cells")
        .accessibilityIdentifier("chooseTableCells")
        .accessibilityValue(model.canCopyTable ? size : "")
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
