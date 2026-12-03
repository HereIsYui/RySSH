import SwiftTerm

// Draw into SwiftTerm's own cells, including its native caret. The layout
// parser is isolated from SSH, which may be between bytes of a VT sequence.
final class TerminalDraftDisplay: TerminalDelegate {
    private lazy var layout = Terminal(delegate: self, options: TerminalOptions(scrollback: 0))
    private var saved: [(BufferLine, BufferLine)] = []
    private var originalCursor = (x: 0, y: 0)
    private var firstChangedRow = 0

    func send(source: Terminal, data: ArraySlice<UInt8>) {}

    func erase(in terminal: Terminal) {
        guard !saved.isEmpty else { return }
        for (line, original) in saved { line.copyFrom(line: original) }
        terminal.buffer.x = originalCursor.x
        terminal.buffer.y = originalCursor.y
        terminal.refresh(startRow: firstChangedRow, endRow: firstChangedRow + saved.count - 1)
        saved.removeAll(keepingCapacity: true)
    }

    func paint(in terminal: Terminal, before: String, markedBefore: String, markedAfter: String, after: String) {
        let origin = terminal.getCursorLocation()
        let columns = terminal.cols
        // A UTF-8 byte budget also bounds the number of occupied cells.
        let bytes = before.utf8.count + markedBefore.utf8.count + markedAfter.utf8.count + after.utf8.count
        let rows = 3 + bytes / max(1, columns - 1)
        if layout.cols != columns || layout.rows < rows { layout.resize(cols: columns, rows: rows) }
        layout.feed(text: "\u{1b}[0m\u{1b}[H\u{1b}[2J")
        layout.buffer.x = origin.x
        layout.feed(text: before)
        layout.feed(text: "\u{1b}[4m" + markedBefore)
        let caret = layout.getCursorLocation()
        layout.feed(text: markedAfter + "\u{1b}[0m" + after)
        let end = layout.getCursorLocation()
        let height = min(terminal.rows, end.y + 1)
        let first = max(0, caret.y + 1 - height)
        let shift = max(0, origin.y + height - terminal.rows)
        let top = origin.y - shift
        let bottom = top + height - 1
        originalCursor = origin
        firstChangedRow = shift == 0 ? top : 0
        for row in firstChangedRow...bottom {
            if let line = terminal.getLine(row: row) { saved.append((line, BufferLine(from: line))) }
        }
        if shift > 0 {
            // Only pan the visible cells. Cancel/resize restores the complete
            // pre-edit screen, including the real position of the remote PTY.
            for row in 0...top {
                if let dst = terminal.getLine(row: row), let src = terminal.getLine(row: row + shift) {
                    dst.copyFrom(line: src)
                }
            }
        }
        for offset in 0..<height {
            let row = first + offset
            guard let src = layout.getLine(row: row), let dst = terminal.getLine(row: top + offset) else { continue }
            let left = row == 0 ? min(origin.x, columns) : 0
            for col in left..<columns {
                let cell = src[col]
                dst[col] = cell.isSimpleRune ? cell : terminal.makeCharData(
                    attribute: cell.attribute, char: layout.getCharacter(for: cell), size: cell.width)
            }
        }
        terminal.buffer.x = caret.x
        terminal.buffer.y = top + caret.y - first
        terminal.refresh(startRow: firstChangedRow, endRow: bottom)
    }
}
