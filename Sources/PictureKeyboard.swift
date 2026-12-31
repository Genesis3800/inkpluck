import AppKit
import Carbon.HIToolbox

/// The picture without a pointer. The arrow keys go from word to word, or from cell to cell while cells are selected, and
/// Shift selects on the way. VoiceOver finds every word as an element of its own.
extension FragmentSelectionView {
    /// Where the arrow keys are, and where Shift began to select.
    struct Place<Spot> {
        var spot: Spot
        var anchor: Spot?
    }

    /// Returns false for a key that does nothing in the picture.
    func press(_ event: NSEvent, in keyboard: CanvasKeyboard) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isSubset(of: .shift) else { return false }
        switch Int(event.keyCode) {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            if isSelectingCells { moveInCells(Int(event.keyCode), selecting: modifiers == .shift) }
            else { moveInWords(Int(event.keyCode), selecting: modifiers == .shift) }
            needsDisplay = true
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            selectPlaceIfNothingIs()
            return keyboard.press(.enter)
        case kVK_Escape: return keyboard.press(.escape)
        case kVK_Tab: return keyboard.press(.tab)
        default: return false
        }
    }

    // MARK: Words

    private func moveInWords(_ key: Int, selecting: Bool) {
        let words = words
        guard !words.isEmpty else { return }
        let selected = wordPlace == nil ? selectedWords : nil
        let current = wordPlace?.spot ?? selected?.upperBound
        // Shift selects the word itself first, and the ones next to it from then on.
        let anchor = selecting ? wordPlace?.anchor ?? selected?.lowerBound : nil
        let next = selecting && anchor == nil ? current ?? 0 : current.map { Self.word(beside: $0, key, in: words) } ?? 0
        if selecting, !select(words, from: anchor ?? next, through: next) { return }
        wordPlace = Place(spot: next, anchor: selecting ? anchor ?? next : nil)
        reveal(words[next].boxes, saying: words[next].text)
    }

    /// The words of the newest piece.
    private var selectedWords: ClosedRange<Int>? {
        guard let range = highlights.last?.span.range, let first = words.firstIndex(where: { $0.range.overlaps(range) }),
              let last = words.lastIndex(where: { $0.range.overlaps(range) }) else { return nil }
        return first...last
    }

    private func select(_ words: [FragmentSpan], from anchor: Int, through spot: Int) -> Bool {
        let range = words[min(anchor, spot)].range.lowerBound..<words[max(anchor, spot)].range.upperBound
        guard let span = map?.span(in: range) else {
            unlocatedText()
            return false
        }
        commitFragment(span, false)
        return true
    }

    /// Left and right follow the text. Up and down go to the nearest word above or below, rather than to another column.
    private static func word(beside index: Int, _ key: Int, in words: [FragmentSpan]) -> Int {
        switch key {
        case kVK_LeftArrow: return max(0, index - 1)
        case kVK_RightArrow: return min(words.count - 1, index + 1)
        default:
            let here = words[index].boxes[0]
            func distance(_ index: Int) -> CGFloat {
                let box = words[index].boxes[0]
                let gap = max(0, box.minX - here.maxX, here.minX - box.maxX)
                return abs(box.midY - here.midY) + gap + abs(box.midX - here.midX) / 10
            }
            return words.indices.filter { key == kVK_DownArrow ? words[$0].boxes[0].midY > here.maxY : words[$0].boxes[0].midY < here.minY }
                .min { distance($0) < distance($1) } ?? index
        }
    }

    // MARK: Cells

    private func moveInCells(_ key: Int, selecting: Bool) {
        guard let selection = cellSelection, let table = placeTable else { return }
        let rows = selection.rows.filter(table.rows.indices.contains)
        var first: Cell?, last: Cell?
        if cellPlace == nil, let top = rows.min(), let bottom = rows.max(), let columns = selection.columns {
            first = (top, columns.lowerBound)
            last = (bottom, columns.upperBound)
        }
        let anchor = selecting ? cellPlace?.anchor ?? first : nil
        var next = cellPlace?.spot ?? (selecting ? last : first) ?? (0, 0)
        // The first key shows where you are, or selects that cell.
        if selecting ? anchor != nil : cellPlace != nil {
            switch key {
            case kVK_LeftArrow: next.column = max(0, next.column - 1)
            case kVK_RightArrow: next.column = min(table.columnBounds.count - 1, next.column + 1)
            case kVK_UpArrow: next.row = max(0, next.row - 1)
            default: next.row = min(table.rowBounds.count - 1, next.row + 1)
            }
        }
        cellPlace = Place(spot: next, anchor: selecting ? anchor ?? next : nil)
        if selecting { selectCells(in: table, from: anchor ?? next, through: next) }
        let text = table.rows[next.row][next.column]
        let unread = selection.unread[table.id]?.contains(TableCell(row: next.row, column: next.column)) == true
        let said = !text.isEmpty ? text : unread ? "Not read" : "Empty"
        reveal([cellBounds(next, in: table)], saying: "\(said), row \(next.row + 1), column \(next.column + 1)")
    }

    private var placeTable: DocumentTable? {
        guard let selection = cellSelection else { return nil }
        return selection.tables.first { $0.id == selection.tableID } ?? selection.tables.first
    }

    private func cellBounds(_ cell: Cell, in table: DocumentTable) -> CGRect {
        table.bounds(rows: cell.row...cell.row, columns: cell.column...cell.column)
    }

    private func selectCells(in table: DocumentTable, from anchor: Cell, through spot: Cell) {
        cellSelection?.commit(table.id, min(anchor.row, spot.row)...max(anchor.row, spot.row),
                              min(anchor.column, spot.column)...max(anchor.column, spot.column), false)
    }

    // MARK: Both

    /// Return copies the word or cell the arrow keys are at if nothing is selected.
    private func selectPlaceIfNothingIs() {
        guard !hasCopyTarget else { return }
        if isSelectingCells, let cell = cellPlace?.spot, let table = placeTable {
            selectCells(in: table, from: cell, through: cell)
        } else if !isSelectingCells, let word = wordPlace?.spot {
            _ = select(words, from: word, through: word)
        }
    }

    private func reveal(_ boxes: [CGRect], saying text: String) {
        let place = boxes.reduce(CGRect.null) { $0.union(region(for: $1, image: imageRect)) }
        scrollToVisible(place.insetBy(dx: -16 * unit, dy: -16 * unit))
        announce(text)
    }

    /// What the ring goes around, in image pixels: the word or cell the arrow keys are at, or else the selection.
    var placeBoxes: [CGRect] {
        if isSelectingCells, let table = placeTable {
            if let cell = cellPlace?.spot { return [cellBounds(cell, in: table)] }
            guard let columns = cellSelection?.columns else { return [] }
            return IndexSet(cellSelection?.rows ?? []).rangeView.map { table.bounds(rows: ClosedRange($0), columns: columns) }
        }
        guard let word = wordPlace?.spot else { return highlights.last?.span.boxes ?? [] }
        return selectedWords?.contains(word) == true ? highlights.last?.span.boxes ?? [] : words[word].boxes
    }
}

/// One word of the picture, for VoiceOver.
final class WordElement: NSAccessibilityElement {
    let span: FragmentSpan
    private weak var canvas: FragmentSelectionView?

    init(_ span: FragmentSpan, in canvas: FragmentSelectionView) {
        self.span = span
        self.canvas = canvas
        super.init()
        setAccessibilityRole(.staticText)
        setAccessibilityValue(span.text)
        setAccessibilityHelp("Press to select this word")
        setAccessibilityParent(canvas)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Add to Selection") { [weak self] in self?.select(adding: true) ?? false }])
    }

    // AppKit asks for these on the main thread.
    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { [canvas, span] in
            guard let canvas, let window = canvas.window, let box = span.boxes.first else { return .zero }
            return window.convertToScreen(canvas.convert(canvas.region(for: box, image: canvas.imageRect), to: nil))
        }
    }

    override func isAccessibilitySelected() -> Bool {
        MainActor.assumeIsolated { [canvas, span] in canvas?.highlights.contains { $0.span.range.overlaps(span.range) } == true }
    }

    override func accessibilityPerformPress() -> Bool { select(adding: false) }

    private func select(adding: Bool) -> Bool {
        MainActor.assumeIsolated { [canvas, span] in
            guard let canvas else { return false }
            canvas.commitFragment(span, adding)
            return true
        }
    }
}
