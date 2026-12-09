import Foundation

/// Minimal VT100-style screen model: replays a PTY byte stream into a grid so
/// a caller can read what a TUI actually shows.
///
/// Claude's REPL redraws by diff. After the first full frame it only rewrites
/// the cells that changed, using relative cursor moves (`CSI n A/B/C/D`),
/// absolute columns (`CSI n G`) and line erases (`CSI K`). Text matched
/// against the raw stream therefore sees the first (often cached) frame plus
/// disconnected fragments such as `7pm (Europe/B` + `rlin)`. Replaying the
/// stream gives the screen as the user saw it.
///
/// Covers what an Ink-style renderer emits: printable text, CR/LF/BS/TAB,
/// cursor movement and positioning, erase in line/display, insert/delete of
/// characters and lines, scrolling, save/restore cursor and the alternate
/// screen. Everything else (SGR colors, modes, OSC titles, DCS strings) is
/// consumed and ignored. Escape sequences may be split across `feed` calls.
struct TerminalScreen: Sendable {
    let rows: Int
    let columns: Int

    /// Bumped on every cell change, so a reader can skip re-reading a screen
    /// that only moved its cursor.
    private(set) var generation = 0

    private var grid: [Row]
    private var cursorRow = 0
    private var cursorColumn = 0
    private var savedCursor: Position?
    /// Main-screen state while the alternate screen is active.
    private var mainScreen: (grid: [Row], cursor: Position)?
    private var state: ParserState = .ground

    init(rows: Int, columns: Int) {
        self.rows = max(1, rows)
        self.columns = max(1, columns)
        self.grid = Array(repeating: Row(), count: max(1, rows))
    }

    /// The visible screen as text, one line per row, trailing blanks trimmed.
    var visibleText: String {
        grid.map { $0.cachedText ?? $0.renderedText }.joined(separator: "\n")
    }

    /// `visibleText`, keeping each row's rendering until that row changes.
    /// A probe redraws a spinner many times a second; re-joining every
    /// 1200-column row each time would dominate the replay.
    mutating func render() -> String {
        for index in grid.indices where grid[index].cachedText == nil {
            grid[index].cachedText = grid[index].renderedText
        }
        return grid.map { $0.cachedText ?? "" }.joined(separator: "\n")
    }

    mutating func feed(_ text: String) {
        for scalar in text.unicodeScalars {
            consume(scalar)
        }
    }

    // MARK: - Model

    /// One screen row: the cells written so far (missing cells are blank; the
    /// second half of a double-width character is "") and its rendered text,
    /// cached until the row changes.
    private struct Row: Sendable {
        var cells: [String] = []
        var cachedText: String?

        var renderedText: String {
            var line = cells.joined()
            while line.last == " " { line.removeLast() }
            return line
        }
    }

    private struct Position: Sendable {
        var row: Int
        var column: Int
    }

    private enum ParserState: Sendable {
        case ground
        case escape
        /// `ESC (` and friends designate a character set with one more byte.
        case escapeIntermediate
        case csi(String)
        case osc
        /// DCS, SOS, PM and APC strings, ignored up to their terminator.
        case controlString
    }

    /// Longest parameter string accepted before a CSI sequence is abandoned.
    private static let maxCSILength = 64

    // MARK: - Parser

    private mutating func consume(_ scalar: Unicode.Scalar) {
        switch state {
        case .ground:
            consumeGround(scalar)
        case .escape:
            consumeEscape(scalar)
        case .escapeIntermediate:
            state = .ground
        case .csi(let parameters):
            consumeCSI(scalar, parameters: parameters)
        case .osc, .controlString:
            if scalar == "\u{07}" {
                state = .ground
            } else if scalar == "\u{1B}" {
                // ESC \ (ST) ends the string; the escape state swallows the "\".
                state = .escape
            }
        }
    }

    private mutating func consumeGround(_ scalar: Unicode.Scalar) {
        switch scalar.value {
        case 0x1B:
            state = .escape
        case 0x0D:
            cursorColumn = 0
        case 0x0A, 0x0B, 0x0C:
            lineFeed()
        case 0x08:
            cursorColumn = max(0, min(cursorColumn, columns - 1) - 1)
        case 0x09:
            cursorColumn = min(columns - 1, (cursorColumn / 8 + 1) * 8)
        case 0x00..<0x20, 0x7F, 0x80..<0xA0:
            break
        default:
            write(scalar)
        }
    }

    private mutating func consumeEscape(_ scalar: Unicode.Scalar) {
        state = .ground
        switch scalar {
        case "[": state = .csi("")
        case "]": state = .osc
        case "P", "X", "^", "_": state = .controlString
        case "(", ")", "*", "+", "-", ".", "/", "#", "%", " ": state = .escapeIntermediate
        case "7": saveCursor()
        case "8": restoreCursor()
        case "D": lineFeed()
        case "E":
            cursorColumn = 0
            lineFeed()
        case "M": reverseIndex()
        case "c": reset()
        case "\u{1B}": state = .escape
        default: break
        }
    }

    private mutating func consumeCSI(_ scalar: Unicode.Scalar, parameters: String) {
        switch scalar.value {
        case 0x40...0x7E:
            state = .ground
            dispatchCSI(final: Character(scalar), parameters: parameters)
        case 0x20...0x3F:
            guard parameters.count < Self.maxCSILength else {
                state = .ground
                return
            }
            state = .csi(parameters + String(Character(scalar)))
        case 0x1B:
            state = .escape
        default:
            // A control character inside a sequence executes and the sequence
            // continues (VT behavior); only the ones that move the cursor matter.
            consumeGround(scalar)
            state = .csi(parameters)
        }
    }

    private mutating func dispatchCSI(final: Character, parameters: String) {
        var body = Substring(parameters)
        let privateMarker = body.first.flatMap { "<=>?".contains($0) ? $0 : nil }
        if privateMarker != nil { body = body.dropFirst() }
        // Intermediate bytes (cursor style `CSI 2 SP q` and similar) never move
        // the cursor or change cells.
        guard !body.contains(where: { $0.asciiValue.map { $0 < 0x30 } ?? false }) else { return }
        let values = body.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        func value(_ index: Int, default fallback: Int) -> Int {
            guard index < values.count, let parsed = values[index] else { return fallback }
            return parsed
        }
        // Counts treat 0 like 1 and stop at the screen size, which every use
        // clamps to anyway, so a huge count cannot overflow or over-allocate.
        func count(_ index: Int = 0) -> Int {
            min(max(1, value(index, default: 1)), max(rows, columns))
        }

        if let privateMarker {
            if privateMarker == "?", final == "h" || final == "l" {
                let modes = values.compactMap { $0 }
                if modes.contains(where: { [47, 1047, 1049].contains($0) }) {
                    final == "h" ? enterAlternateScreen() : leaveAlternateScreen()
                }
            }
            return
        }

        switch final {
        case "A":
            cursorRow = max(0, cursorRow - count())
            clampColumn()
        case "B", "e":
            cursorRow = min(rows - 1, cursorRow + count())
            clampColumn()
        case "C", "a":
            cursorColumn = min(columns - 1, cursorColumn + count())
        case "D":
            cursorColumn = max(0, min(cursorColumn, columns - 1) - count())
        case "E":
            cursorRow = min(rows - 1, cursorRow + count())
            cursorColumn = 0
        case "F":
            cursorRow = max(0, cursorRow - count())
            cursorColumn = 0
        case "G", "`":
            cursorColumn = clamp(count() - 1, upper: columns - 1)
        case "H", "f":
            cursorRow = clamp(count(0) - 1, upper: rows - 1)
            cursorColumn = clamp(count(1) - 1, upper: columns - 1)
        case "d":
            cursorRow = clamp(count() - 1, upper: rows - 1)
            clampColumn()
        case "J":
            eraseInDisplay(mode: value(0, default: 0))
        case "K":
            eraseInLine(mode: value(0, default: 0))
        case "X":
            eraseCharacters(count())
        case "P":
            deleteCharacters(count())
        case "@":
            insertBlanks(count())
        case "L":
            insertLines(count())
        case "M":
            deleteLines(count())
        case "S":
            scrollUp(count())
        case "T":
            scrollDown(count())
        case "s":
            saveCursor()
        case "u":
            restoreCursor()
        default:
            break
        }
    }

    // MARK: - Cells

    /// The single path for changing a row's cells: drops that row's cached
    /// rendering and bumps `generation`.
    private mutating func updateRow(_ index: Int, _ change: (inout [String]) -> Void) {
        change(&grid[index].cells)
        grid[index].cachedText = nil
        generation &+= 1
    }

    /// Replaces whole rows (scrolling, line insertion, clearing).
    private mutating func replaceRows(_ change: (inout [Row]) -> Void) {
        change(&grid)
        generation &+= 1
    }

    private mutating func write(_ scalar: Unicode.Scalar) {
        let width = Self.displayWidth(of: scalar)
        if width == 0 {
            appendToPreviousCell(scalar)
            return
        }
        if cursorColumn + width > columns {
            // Autowrap: the character goes to the start of the next line.
            cursorColumn = 0
            lineFeed()
        }
        let column = cursorColumn
        let text = String(Character(scalar))
        let hasContinuation = width == 2 && column + 1 < columns
        updateRow(cursorRow) { cells in
            Self.setCell(&cells, column: column, to: text)
            if hasContinuation {
                // The second half is a continuation marker, not a character.
                Self.pad(&cells, through: column + 1)
                if column + 2 < cells.count, cells[column + 2].isEmpty {
                    cells[column + 2] = " "
                }
                cells[column + 1] = ""
            }
        }
        cursorColumn += width
    }

    private mutating func appendToPreviousCell(_ scalar: Unicode.Scalar) {
        var column = min(cursorColumn, columns) - 1
        let cells = grid[cursorRow].cells
        while column >= 0, column < cells.count, cells[column].isEmpty {
            column -= 1
        }
        guard column >= 0, column < cells.count else { return }
        let target = column
        updateRow(cursorRow) { cells in
            cells[target].unicodeScalars.append(scalar)
        }
    }

    private static func setCell(_ cells: inout [String], column: Int, to value: String) {
        pad(&cells, through: column)
        // Overwriting either half of a wide character blanks its other half.
        if cells[column].isEmpty, column > 0 {
            cells[column - 1] = " "
        }
        if column + 1 < cells.count, cells[column + 1].isEmpty {
            cells[column + 1] = " "
        }
        cells[column] = value
    }

    private static func pad(_ cells: inout [String], through column: Int) {
        if cells.count <= column {
            cells.append(contentsOf: Array(repeating: " ", count: column - cells.count + 1))
        }
    }

    private mutating func eraseInLine(mode: Int) {
        let column = min(cursorColumn, columns - 1)
        guard !grid[cursorRow].cells.isEmpty else { return }
        updateRow(cursorRow) { cells in
            switch mode {
            case 0:
                if cells.count > column { cells.removeSubrange(column...) }
            case 1:
                for index in 0...column where index < cells.count { cells[index] = " " }
            default:
                cells = []
            }
        }
    }

    private mutating func eraseInDisplay(mode: Int) {
        switch mode {
        case 0:
            eraseInLine(mode: 0)
            let below = cursorRow + 1
            replaceRows { grid in
                for row in below..<grid.count { grid[row] = Row() }
            }
        case 1:
            eraseInLine(mode: 1)
            let above = cursorRow
            replaceRows { grid in
                for row in 0..<above { grid[row] = Row() }
            }
        default:
            replaceRows { grid in
                grid = Array(repeating: Row(), count: grid.count)
            }
        }
    }

    private mutating func eraseCharacters(_ count: Int) {
        let start = min(cursorColumn, columns - 1)
        let end = min(start + count, grid[cursorRow].cells.count)
        guard start < end else { return }
        updateRow(cursorRow) { cells in
            for index in start..<end { cells[index] = " " }
        }
    }

    private mutating func deleteCharacters(_ count: Int) {
        let start = min(cursorColumn, columns - 1)
        let available = grid[cursorRow].cells.count
        guard start < available else { return }
        updateRow(cursorRow) { cells in
            cells.removeSubrange(start..<min(start + count, available))
        }
    }

    private mutating func insertBlanks(_ count: Int) {
        let start = min(cursorColumn, columns - 1)
        guard start < grid[cursorRow].cells.count else { return }
        let limit = columns
        updateRow(cursorRow) { cells in
            cells.insert(contentsOf: Array(repeating: " ", count: count), at: start)
            if cells.count > limit { cells.removeSubrange(limit...) }
        }
    }

    private mutating func insertLines(_ count: Int) {
        let row = cursorRow
        let amount = min(count, rows - row)
        replaceRows { grid in
            grid.insert(contentsOf: Array(repeating: Row(), count: amount), at: row)
            grid.removeLast(amount)
        }
        cursorColumn = 0
    }

    private mutating func deleteLines(_ count: Int) {
        let row = cursorRow
        let amount = min(count, rows - row)
        replaceRows { grid in
            grid.removeSubrange(row..<(row + amount))
            grid.append(contentsOf: Array(repeating: Row(), count: amount))
        }
        cursorColumn = 0
    }

    // MARK: - Cursor and scrolling

    private mutating func lineFeed() {
        if cursorRow == rows - 1 {
            scrollUp(1)
        } else {
            cursorRow += 1
        }
    }

    private mutating func reverseIndex() {
        if cursorRow == 0 {
            scrollDown(1)
        } else {
            cursorRow -= 1
        }
    }

    private mutating func scrollUp(_ count: Int) {
        let amount = min(count, rows)
        replaceRows { grid in
            grid.removeFirst(amount)
            grid.append(contentsOf: Array(repeating: Row(), count: amount))
        }
    }

    private mutating func scrollDown(_ count: Int) {
        let amount = min(count, rows)
        replaceRows { grid in
            grid.removeLast(amount)
            grid.insert(contentsOf: Array(repeating: Row(), count: amount), at: 0)
        }
    }

    private mutating func clampColumn() {
        cursorColumn = min(cursorColumn, columns - 1)
    }

    private func clamp(_ value: Int, upper: Int) -> Int {
        min(max(0, value), upper)
    }

    private mutating func saveCursor() {
        savedCursor = Position(row: cursorRow, column: cursorColumn)
    }

    private mutating func restoreCursor() {
        guard let savedCursor else {
            cursorRow = 0
            cursorColumn = 0
            return
        }
        cursorRow = min(savedCursor.row, rows - 1)
        cursorColumn = min(savedCursor.column, columns - 1)
    }

    private mutating func enterAlternateScreen() {
        guard mainScreen == nil else { return }
        mainScreen = (grid, Position(row: cursorRow, column: cursorColumn))
        replaceRows { grid in
            grid = Array(repeating: Row(), count: grid.count)
        }
    }

    private mutating func leaveAlternateScreen() {
        guard let saved = mainScreen else { return }
        mainScreen = nil
        replaceRows { grid in
            grid = saved.grid
        }
        cursorRow = saved.cursor.row
        cursorColumn = saved.cursor.column
    }

    private mutating func reset() {
        replaceRows { grid in
            grid = Array(repeating: Row(), count: grid.count)
        }
        cursorRow = 0
        cursorColumn = 0
        savedCursor = nil
        mainScreen = nil
    }

    // MARK: - Width

    /// Terminal cell width, close to what JavaScript `string-width` (used by
    /// Ink) reports, so relative cursor moves line up with the renderer's model.
    static func displayWidth(of scalar: Unicode.Scalar) -> Int {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        if scalar.properties.isEmojiPresentation { return 2 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}
