import Foundation
import Testing
@testable import C5hCore

@Suite("TerminalScreen")
struct TerminalScreenTests {
    private let esc = "\u{1B}"

    private func screen(_ input: String, rows: Int = 5, columns: Int = 80) -> TerminalScreen {
        var screen = TerminalScreen(rows: rows, columns: columns)
        screen.feed(input)
        return screen
    }

    private func lines(_ screen: TerminalScreen) -> [String] {
        screen.visibleText.components(separatedBy: "\n")
    }

    @Test("Absolute column moves place words the way the renderer spaces them")
    func absoluteColumns() {
        let result = screen("\(esc)[3GCurrent\(esc)[11Gweek\(esc)[16G(Fable)")
        #expect(lines(result)[0] == "  Current week (Fable)")
    }

    @Test("Relative moves patch cells in place and erase the rest of the line")
    func relativePatch() {
        let result = screen("Resets 6:59pm (Europe/Berlin)\r\nnext line\(esc)[1A\r\(esc)[7C7pm (Europe/B\(esc)[22Grlin)\(esc)[K")
        #expect(lines(result)[0] == "Resets 7pm (Europe/Berlin)")
        #expect(lines(result)[1] == "next line")
    }

    @Test("Escape sequences split across feeds still apply")
    func splitSequences() {
        var result = TerminalScreen(rows: 3, columns: 40)
        result.feed("ab\(esc)")
        result.feed("[")
        result.feed("6")
        result.feed("Gx")
        #expect(lines(result)[0] == "ab   x")
    }

    @Test("A line feed on the last row scrolls the screen up")
    func scrolls() {
        let result = screen("one\r\ntwo\r\nthree", rows: 2)
        #expect(lines(result) == ["two", "three"])
    }

    @Test("Save and restore cursor")
    func saveRestore() {
        #expect(lines(screen("\(esc)7abc\(esc)8X"))[0] == "Xbc")
        #expect(lines(screen("\(esc)[sabc\(esc)[uY"))[0] == "Ybc")
    }

    @Test("Titles, colors and private modes leave no text behind")
    func ignoresNonPrintingSequences() {
        let result = screen("\(esc)]0;✳ Claude Code\u{07}\(esc)[?25l\(esc)[>0q\(esc)[1mbold\(esc)[0m\(esc)[?2004h")
        #expect(lines(result)[0] == "bold")
    }

    @Test("Erase in display and absolute positioning")
    func eraseAndPosition() {
        let result = screen("first\r\nsecond\(esc)[2J\(esc)[2;3Hz")
        #expect(lines(result)[0] == "")
        #expect(lines(result)[1] == "  z")
    }

    @Test("Clearing lines from the top removes a dialog")
    func clearsLinesTopDown() {
        var input = "a\r\nb\r\nc\(esc)[H"
        for _ in 0..<3 { input += "\(esc)[2K\(esc)[1B" }
        #expect(screen(input).visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("Wide characters take two cells")
    func wideCharacters() {
        let result = screen("中a\r\(esc)[3Gz")
        #expect(lines(result)[0] == "中z")
    }

    @Test("Moving up stops at the top row")
    func cursorUpClamps() {
        let result = screen("x\(esc)[99Ay")
        #expect(lines(result)[0] == "xy")
    }

    @Test("UTF-8 split across reads decodes once complete")
    func utf8StreamDecoder() {
        var decoder = UTF8StreamDecoder()
        let bar = Array("█".utf8)
        #expect(bar.count == 3)
        #expect(decoder.decode([0x61] + bar.prefix(1)) == "a")
        #expect(decoder.decode(Array(bar[1...]) + [0x62]) == "█b")
        #expect(decoder.decode([]) == "")
    }

    @Test("Huge CSI counts clamp to the screen instead of overflowing")
    func hugeCountsClamp() {
        let prefix = "\r\nabc\r\(esc)[1C\(esc)[9223372036854775807"
        #expect(lines(screen(prefix + "Cz", rows: 3, columns: 10))[1] == "abc      z")
        #expect(lines(screen(prefix + "Bz", rows: 3, columns: 10))[2] == " z")
        #expect(lines(screen(prefix + "Xz", rows: 3, columns: 10))[1] == "az")
        #expect(lines(screen(prefix + "Pz", rows: 3, columns: 10))[1] == "az")
        #expect(lines(screen(prefix + "@z", rows: 3, columns: 10))[1] == "az")
    }

    @Test("Invalid UTF-8 is substituted, not held back")
    func utf8InvalidBytes() {
        var decoder = UTF8StreamDecoder()
        #expect(decoder.decode([0x61, 0xFF]) == "a\u{FFFD}")
        #expect(decoder.decode([0x80, 0x80, 0x80, 0x80]).allSatisfy { $0 == "\u{FFFD}" })
    }
}
