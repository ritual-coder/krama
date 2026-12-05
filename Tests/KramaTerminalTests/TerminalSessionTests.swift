import Foundation
import Testing
@testable import KramaTerminal

/// A shell that reads no rc files and has its home inside the repo's build folder,
/// so tests neither depend on nor touch the developer's real home.
@MainActor
func makeTestShell(cols: Int = 80, rows: Int = 24) throws -> TerminalSession {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let home = root.appendingPathComponent(".build/test-home").path
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    let session = try TerminalSession(
        cols: cols, rows: rows, command: ["/bin/zsh", "-f"],
        environment: ["HOME": home, "ZDOTDIR": home, "TERM": "xterm-256color", "PS1": "$ ",
                      "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
        directory: home)
    session.pumpUntilQuiet()
    return session
}

@MainActor
private func rows(_ s: TerminalSession) -> [String] {
    let g = s.grid()
    return (0..<g.rows).map { g.text(row: $0).trimmingCharacters(in: .whitespaces) }
}

@MainActor @Test func shellOutputAndColoursReachTheGrid() throws {
    let s = try makeTestShell()
    s.send(text: "printf '\\033[31mRED\\033[0m plain\\n'\r")
    s.pumpUntilQuiet()
    let g = s.grid()
    let y = try #require((0..<g.rows).first { g.text(row: $0).hasPrefix("RED plain") })
    #expect(g[0, y].foreground != nil)   // "R" carries its own colour
    #expect(g[4, y].foreground == nil)   // "p" of plain uses the default
    #expect(g.cursor != nil)
}

@MainActor @Test func keysAreEncodedForTheCurrentMode() throws {
    let s = try makeTestShell()
    #expect(s.key(KeyInput(.up)) == [0x1B, 0x5B, 0x41])          // ESC [ A at a shell prompt
    s.pumpUntilQuiet()
    s.send(text: "sleep 100\r"); s.pumpUntilQuiet()
    #expect(s.key(KeyInput(.character("c"), modifiers: .control)) == [0x03])
    s.pumpUntilQuiet()
    for ch in "echo ok" { s.key(KeyInput(ch == " " ? .space : .character(ch), text: String(ch))) }
    s.key(KeyInput(.enter)); s.pumpUntilQuiet()
    #expect(rows(s).contains("ok"))

    s.send(text: "vim -u NONE -i NONE -n\r"); s.pumpUntilQuiet()
    #expect(s.key(KeyInput(.up)) == [0x1B, 0x4F, 0x41])          // ESC O A: vim asked for application keys
}

@MainActor @Test func resizeReachesTheProgram() throws {
    let s = try makeTestShell()
    s.resize(cols: 100, rows: 30, cellWidth: 10, cellHeight: 20)
    s.send(text: "stty size\r"); s.pumpUntilQuiet()
    #expect(rows(s).contains("30 100"))
    #expect(s.grid().cols == 100 && s.grid().rows == 30)
}

@MainActor @Test func pasteIsBracketedOnlyWhenAsked() throws {
    let s = try makeTestShell()
    // cat -v shows control bytes, so the bracketed-paste markers become visible text.
    s.send(text: "cat -v\r"); s.pumpUntilQuiet()
    s.paste("plain"); s.send(text: "\r"); s.pumpUntilQuiet()
    #expect(rows(s).contains("plain"))
    s.key(KeyInput(.character("c"), modifiers: .control)); s.pumpUntilQuiet()

    s.send(text: "printf '\\033[?2004h'; cat -v\r"); s.pumpUntilQuiet()
    s.paste("wrapped"); s.send(text: "\r"); s.pumpUntilQuiet()
    #expect(rows(s).contains { $0.contains("^[[200~wrapped^[[201~") })
}

@MainActor @Test func scrollbackShowsOlderLines() throws {
    let s = try makeTestShell()
    s.send(text: "seq 1 100\r"); s.pumpUntilQuiet()
    #expect(!rows(s).contains("1"))
    s.scroll(lines: -1000)
    #expect(rows(s).contains("1"))
    s.scrollToBottom()
    #expect(rows(s).contains("100"))
}

@MainActor @Test func exitIsReported() throws {
    let s = try makeTestShell()
    var exited = false
    s.onExit = { exited = true }
    s.send(text: "exit\r"); s.pumpUntilQuiet()
    #expect(exited && s.hasExited)
}

@MainActor @Test func selectionMarksCellsAndCopiesText() throws {
    let s = try makeTestShell()
    s.send(text: "clear; echo alpha beta gamma\r"); s.pumpUntilQuiet()
    let g = s.grid()
    let y = try #require((0..<g.rows).first { g.text(row: $0).hasPrefix("alpha beta gamma") })
    #expect(s.selectedText() == nil)

    s.selectWord(at: (x: 7, y: y))                       // inside "beta"
    #expect(s.selectedText() == "beta")
    let marked = s.grid()
    #expect((0..<marked.cols).filter { marked[$0, y].selected } == [6, 7, 8, 9])

    s.select(from: (x: 15, y: y), to: (x: 6, y: y))      // dragged right to left
    #expect(s.selectedText() == "beta gamma")
    s.selectLine(at: (x: 0, y: y))
    #expect(s.selectedText() == "alpha beta gamma")

    s.clearSelection()
    #expect(s.selectedText() == nil)
    #expect(!s.grid().cells.contains { $0.selected })
}

@MainActor @Test func stylesAndWideCharactersReachTheGrid() throws {
    let s = try makeTestShell()
    // bold B, italic I, underlined U, struck S, faint F, plain P, then a wide character.
    s.send(text: "clear; printf '\\033[1mB\\033[0m\\033[3mI\\033[0m\\033[4mU\\033[0m\\033[9mS\\033[0m\\033[2mF\\033[0mP\\346\\227\\245x\\n'\r")
    s.pumpUntilQuiet()
    let g = s.grid()
    let y = try #require((0..<g.rows).first { g.text(row: $0).hasPrefix("BIUSFP") })
    #expect(g[0, y].style == .bold)
    #expect(g[1, y].style == .italic)
    #expect(g[2, y].style == .underline)
    #expect(g[3, y].style == .strikethrough)
    #expect(g[4, y].style == .faint)
    #expect(g[5, y].style == [] && g[5, y].width == 1)
    #expect(g[6, y].text == "日" && g[6, y].width == 2)   // wide head
    #expect(g[7, y].width == 0)                           // the cell it spills into
    #expect(g[8, y].text == "x" && g[8, y].width == 1)
}

@MainActor @Test func mouseIsReportedOnlyWhenTheProgramAsks() throws {
    let s = try makeTestShell()
    s.cellPixelSize = (10, 20)
    let click = MouseInput(.press, .left, x: 35, y: 45)            // column 4, row 3 (1-based)
    #expect(!s.wantsMouse)
    #expect(s.mouse(click).isEmpty)                                // nobody asked: nothing is sent
    #expect(!s.isAlternateScreen)

    // Turn on click tracking with SGR coordinates, as vim, htop and tmux do.
    s.send(text: "printf '\\033[?1000h\\033[?1006h'; cat -v\r"); s.pumpUntilQuiet()
    #expect(s.wantsMouse)
    #expect(String(decoding: s.mouse(click), as: UTF8.self) == "\u{1B}[<0;4;3M")
    #expect(String(decoding: s.mouse(MouseInput(.release, .left, x: 35, y: 45)), as: UTF8.self) == "\u{1B}[<0;4;3m")
    #expect(String(decoding: s.mouse(MouseInput(.press, .wheelUp, x: 35, y: 45)), as: UTF8.self) == "\u{1B}[<64;4;3M")
    #expect(String(decoding: s.mouse(MouseInput(.press, .right, x: 0, y: 0)), as: UTF8.self) == "\u{1B}[<2;1;1M")
    s.pumpUntilQuiet()
    // cat -v echoes what the program actually received.
    #expect(s.grid().cells.map(\.text).joined().contains("^[[<0;4;3M^[[<0;4;3m^[[<64;4;3M"))
}

@MainActor @Test func largePasteIsNotTruncated() throws {
    let s = try makeTestShell()
    // Exceeds the macOS PTY input buffer (~1-4 KB) to exercise queued non-blocking writes.
    s.send(text: "(stty -icanon -echo && echo READY && head -c 16384 | wc -c)\r")
    s.pumpUntilQuiet()
    #expect(rows(s).contains("READY"))
    s.paste(String(repeating: "a", count: 16_384))
    s.pumpUntilQuiet()
    #expect(rows(s).contains { $0.contains("16384") })
}

@MainActor @Test func workingDirectoryAndScrollbackRestore() throws {
    let s1 = try makeTestShell()
    s1.send(text: "cd /tmp && echo SCROLLBACK_MARKER_XYZ\r")
    s1.pumpUntilQuiet()
    let cwd = try #require(s1.workingDirectory)
    #expect(cwd.hasSuffix("/tmp"))
    let saved = s1.scrollbackText()
    #expect(saved.contains("SCROLLBACK_MARKER_XYZ"))

    let s2 = try makeTestShell()
    s2.restoreScrollback(saved)
    let visible = rows(s2).joined(separator: "\n")
    #expect(visible.contains("SCROLLBACK_MARKER_XYZ"))
}

@MainActor @Test func childShellDoesNotInheritParentFileDescriptors() throws {
    // Open a raw pipe WITHOUT FD_CLOEXEC (matching sockets/serial fds without CLOEXEC)
    var fds: [Int32] = [-1, -1]
    #expect(pipe(&fds) == 0)
    defer {
        if fds[0] >= 0 { close(fds[0]) }
        if fds[1] >= 0 { close(fds[1]) }
    }
    let writeFD = fds[1]
    let flags = fcntl(writeFD, F_GETFD)
    _ = fcntl(writeFD, F_SETFD, flags & ~FD_CLOEXEC)

    let s = try makeTestShell()
    // Ask the child shell whether `writeFD` is still open
    s.send(text: "(true >&\(writeFD)) 2>/dev/null && echo FD_LEAKED || echo FD_CLOSED\r")
    s.pumpUntilQuiet()
    let out = rows(s)
    #expect(out.contains("FD_CLOSED"))
    #expect(!out.contains("FD_LEAKED"))
}

@Test func linkedGhosttyVersionMatchesPinnedRelease() {
    #expect(TerminalSession.linkedGhosttyVersion == "1.0.2")
}
