import Darwin
import Foundation
import GhosttyVt

public struct TerminalError: Error, CustomStringConvertible {
    public let description: String
}

/// One key press, described without AppKit so this module stays UI-free.
public struct KeyInput: Sendable {
    public enum Key: Sendable, Equatable {
        case enter, tab, backspace, escape, delete, space
        case up, down, left, right, home, end, pageUp, pageDown
        case function(Int)
        case character(Character)
        case unidentified
    }
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: GHOSTTY_MODS_SHIFT)
        public static let control = Modifiers(rawValue: GHOSTTY_MODS_CTRL)
        public static let option = Modifiers(rawValue: GHOSTTY_MODS_ALT)
        public static let command = Modifiers(rawValue: GHOSTTY_MODS_SUPER)
    }
    public var key: Key
    public var modifiers: Modifiers
    /// The text the key produces, if any (nil for arrows, Ctrl combinations...).
    public var text: String?

    public init(_ key: Key, modifiers: Modifiers = [], text: String? = nil) {
        self.key = key; self.modifiers = modifiers; self.text = text
    }
}

/// One mouse event, positioned in pixels from the top-left of the terminal's grid.
public struct MouseInput: Sendable {
    public enum Action: Sendable { case press, release, motion }
    public enum Button: Sendable { case none, left, right, middle, wheelUp, wheelDown }
    public var action: Action
    public var button: Button
    public var x: Float, y: Float
    public var modifiers: KeyInput.Modifiers

    public init(_ action: Action, _ button: Button, x: Float, y: Float, modifiers: KeyInput.Modifiers = []) {
        self.action = action; self.button = button; self.x = x; self.y = y; self.modifiers = modifiers
    }
}

public struct TerminalColor: Sendable, Equatable {
    public var r: UInt8, g: UInt8, b: UInt8
    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) { self.r = r; self.g = g; self.b = b }
}

public struct TerminalStyle: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let bold = TerminalStyle(rawValue: 1 << 0)
    public static let italic = TerminalStyle(rawValue: 1 << 1)
    public static let faint = TerminalStyle(rawValue: 1 << 2)
    public static let underline = TerminalStyle(rawValue: 1 << 3)
    public static let strikethrough = TerminalStyle(rawValue: 1 << 4)
    public static let invisible = TerminalStyle(rawValue: 1 << 5)
}

public struct TerminalCell: Sendable, Equatable {
    public var text = ""
    public var style: TerminalStyle = []
    /// 1 for a normal cell, 2 for a wide character (CJK, emoji), 0 for the cell a wide
    /// character spills into, which draws nothing itself.
    public var width = 1
    /// nil = the terminal's default colour.
    public var foreground: TerminalColor?
    public var background: TerminalColor?
    public var inverse = false
    public var selected = false

    public init(text: String = "", style: TerminalStyle = [], width: Int = 1) {
        self.text = text; self.style = style; self.width = width
    }
}

public struct TerminalGrid: Sendable {
    public var cols = 0, rows = 0
    public var cells: [TerminalCell] = []  // row-major, rows * cols
    public var cursor: (x: Int, y: Int)?

    public subscript(x: Int, y: Int) -> TerminalCell { cells[y * cols + x] }
    public func text(row y: Int) -> String {
        (0..<cols).map { self[$0, y].text.isEmpty ? " " : self[$0, y].text }.joined()
    }
}

/// A shell (or any program) running on a PTY, with libghostty-vt keeping its screen.
///
/// shortcut: PTY reads, terminal state and rendering all run on the main thread, which is
/// simple and correct for a few panes. Move PTY parsing to its own thread, handing the
/// renderer a snapshot, when profiling shows main-thread stalls (KRAMA_SPEC.md section 4.1).
@MainActor
public final class TerminalSession {
    public private(set) var cols: Int
    public private(set) var rows: Int
    /// Called on the main thread whenever the screen may have changed.
    public var onChange: (() -> Void)?
    /// Called once when the program exits or the PTY closes.
    public var onExit: (() -> Void)?
    public private(set) var hasExited = false

    nonisolated(unsafe) private var terminal: GhosttyTerminal?
    nonisolated(unsafe) private var renderState: GhosttyRenderState?
    nonisolated(unsafe) private var rowIterator: GhosttyRenderStateRowIterator?
    nonisolated(unsafe) private var rowCells: GhosttyRenderStateRowCells?
    nonisolated(unsafe) private var keyEncoder: GhosttyKeyEncoder?
    nonisolated(unsafe) private var mouseEncoder: GhosttyMouseEncoder?
    private var buttonsDown = 0
    /// Version string reported at runtime by the linked `libghostty-vt` library.
    public nonisolated static var linkedGhosttyVersion: String {
        var raw = GhosttyString(ptr: nil, len: 0)
        guard ghostty_build_info(GHOSTTY_BUILD_INFO_VERSION_STRING, &raw) == GHOSTTY_SUCCESS,
              let ptr = raw.ptr else {
            return ""
        }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: raw.len), as: UTF8.self)
    }

    /// Size of one cell in pixels, as drawn. The renderer sets it; mouse reports need it.
    public var cellPixelSize: (width: Int, height: Int) = (1, 1)
    private let pid: pid_t
    private let master: Int32
    /// The PTY fd for the C write callback, which must not touch actor state.
    nonisolated(unsafe) private let masterBox: UnsafeMutablePointer<Int32>
    nonisolated(unsafe) private var readSource: DispatchSourceRead?
    nonisolated(unsafe) private var writeSource: DispatchSourceWrite?
    private var pendingWrite: [UInt8] = []
    nonisolated(unsafe) private var reaped = false

    /// - Parameters:
    ///   - command: program and arguments; `command[0]` is the path to execute.
    ///   - argv0: what the program sees as its own name (a login shell wants "-zsh").
    public init(cols: Int, rows: Int, command: [String], argv0: String? = nil,
                environment: [String: String], directory: String) throws {
        precondition(!command.isEmpty && cols > 0 && rows > 0)
        self.cols = cols; self.rows = rows

        // Everything the child needs is built before forking: after fork only
        // async-signal-safe calls are allowed.
        var args = command; args[0] = argv0 ?? command[0]
        let argv: [UnsafeMutablePointer<CChar>?] = args.map { (s: String) in strdup(s) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { (kv) in strdup("\(kv.key)=\(kv.value)") } + [nil]
        let path = strdup(command[0]), dir = strdup(directory)
        defer { (argv + envp + [path, dir]).forEach { free($0) } }

        var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        // Compute fd table size before fork: only async-signal-safe calls are allowed in the child.
        let maxFD = max(Int32(3), getdtablesize())
        var fd: Int32 = -1
        let child = forkpty(&fd, nil, nil, &size)
        guard child >= 0 else { throw TerminalError(description: "forkpty failed: \(String(cString: strerror(errno)))") }
        if child == 0 {
            var closeFD: Int32 = 3
            while closeFD < maxFD {
                _ = close(closeFD)
                closeFD += 1
            }
            chdir(dir)
            execve(path, argv, envp)
            _exit(127)
        }
        pid = child; master = fd
        masterBox = .allocate(capacity: 1); masterBox.initialize(to: fd)
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        try Self.check(ghostty_terminal_new(nil, &terminal, UInt16(cols), UInt16(rows)), "terminal_new")
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, masterBox), "set USERDATA")
        // Replies the terminal owes the program (cursor position reports...) go back to the PTY.
        let onWritePty: GhosttyTerminalWritePtyFn = { _, userdata, data, len in
            guard let userdata, let data else { return }
            _ = write(userdata.assumingMemoryBound(to: Int32.self).pointee, data, len)
        }
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                                            unsafeBitCast(onWritePty, to: UnsafeRawPointer.self)), "set WRITE_PTY")
        try Self.check(ghostty_render_state_new(nil, &renderState), "render_state_new")
        try Self.check(ghostty_render_state_row_iterator_new(nil, &rowIterator), "row_iterator_new")
        try Self.check(ghostty_render_state_row_cells_new(nil, &rowCells), "row_cells_new")
        try Self.check(ghostty_key_encoder_new(nil, &keyEncoder), "key_encoder_new")
        try Self.check(ghostty_mouse_encoder_new(nil, &mouseEncoder), "mouse_encoder_new")
        var dedupe = true  // report motion once per cell, not once per pixel
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &dedupe)
    }

    private nonisolated func freeGhosttyHandles() {
        if let mouseEncoder { ghostty_mouse_encoder_free(mouseEncoder); self.mouseEncoder = nil }
        if let keyEncoder { ghostty_key_encoder_free(keyEncoder); self.keyEncoder = nil }
        if let rowCells { ghostty_render_state_row_cells_free(rowCells); self.rowCells = nil }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator); self.rowIterator = nil }
        if let renderState { ghostty_render_state_free(renderState); self.renderState = nil }
        if let terminal { ghostty_terminal_free(terminal); self.terminal = nil }
    }

    deinit {
        // Runs wherever the last reference drops; only touches values captured at init.
        readSource?.cancel(); readSource = nil
        writeSource?.cancel(); writeSource = nil
        freeGhosttyHandles()
        if !reaped && pid > 0 {
            kill(pid, SIGHUP)
        }
        close(master)
        masterBox.deallocate()
        if !reaped {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                let childPid = pid
                DispatchQueue.global(qos: .utility).async {
                    var s: Int32 = 0
                    _ = waitpid(childPid, &s, 0)
                }
            }
        }
    }

    private static func check(_ result: GhosttyResult, _ what: String) throws {
        guard result == GHOSTTY_SUCCESS else { throw TerminalError(description: "\(what) failed: \(result)") }
    }

    // MARK: Output from the program

    /// Start reading the PTY on the main queue. Without this, call `pump()` yourself.
    public func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { _ = self?.pump() }
        }
        source.resume()
        readSource = source
    }

    /// Feed the terminal everything the PTY has right now. Returns the byte count.
    @discardableResult
    public func pump() -> Int {
        guard !hasExited else { return 0 }
        drainPendingWrites()
        var buffer = [UInt8](repeating: 0, count: 65536)
        var total = 0
        let maxBytesPerPump = 1 << 20
        while total < maxBytesPerPump {
            let n = read(master, &buffer, buffer.count)
            if n > 0 {
                ghostty_terminal_vt_write(terminal, buffer, n)
                total += n
                drainPendingWrites()
                continue
            }
            if n == 0 || (errno != EAGAIN && errno != EINTR) { exited() }
            break
        }
        if total > 0 { onChange?() }
        return total
    }

    /// For tests and tools without a run loop: pump until the PTY has been quiet for `quietMs`.
    public func pumpUntilQuiet(quietMs: Int32 = 400) {
        while !hasExited {
            let events = Int16(POLLIN) | (pendingWrite.isEmpty ? 0 : Int16(POLLOUT))
            var fds = pollfd(fd: master, events: events, revents: 0)
            guard poll(&fds, 1, quietMs) > 0 else { break }
            if (fds.revents & Int16(POLLOUT)) != 0 { drainPendingWrites() }
            if (fds.revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR))) != 0 { pump() }
        }
    }

    private func exited() {
        guard !hasExited else { return }
        hasExited = true
        readSource?.cancel(); readSource = nil
        writeSource?.cancel(); writeSource = nil
        pendingWrite.removeAll()
        if !reaped {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { reaped = true }
        }
        onExit?()
    }

    // MARK: Input to the program

    public func send(_ bytes: [UInt8]) {
        guard !hasExited, !bytes.isEmpty else { return }
        pendingWrite.append(contentsOf: bytes)
        drainPendingWrites()
        if !pendingWrite.isEmpty, writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: master, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.drainPendingWrites() }
            }
            source.resume()
            writeSource = source
        }
    }

    private func drainPendingWrites() {
        guard !hasExited else { pendingWrite.removeAll(); writeSource?.cancel(); writeSource = nil; return }
        while !pendingWrite.isEmpty {
            let n = pendingWrite.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            if n > 0 {
                pendingWrite.removeFirst(n)
                continue
            }
            if n < 0 && errno == EINTR { continue }
            break
        }
        if pendingWrite.isEmpty {
            writeSource?.cancel()
            writeSource = nil
        }
    }

    public func send(text: String) { send(Array(text.utf8)) }

    /// Encode a key press for the program's current keyboard mode and send it.
    /// Returns the bytes sent.
    @discardableResult
    public func key(_ input: KeyInput) -> [UInt8] {
        scrollToBottom()
        var event: GhosttyKeyEvent?
        guard ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS else { return [] }
        defer { ghostty_key_event_free(event) }
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, Self.ghosttyKey(input.key))
        ghostty_key_event_set_mods(event, GhosttyMods(input.modifiers.rawValue))
        if case .character(let ch) = input.key, let scalar = ch.lowercased().unicodeScalars.first {
            ghostty_key_event_set_unshifted_codepoint(event, scalar.value)
        }
        // Picks up application cursor keys, Kitty keyboard flags and the rest from the terminal.
        ghostty_key_encoder_set_from_terminal(keyEncoder, terminal)

        var out = [UInt8](repeating: 0, count: 128)
        var written = 0
        let utf8 = Array((input.text ?? "").utf8)
        let rc = utf8.withUnsafeBufferPointer { p -> GhosttyResult in
            if !utf8.isEmpty { ghostty_key_event_set_utf8(event, GhosttyString(ptr: p.baseAddress, len: p.count)) }
            return ghostty_key_encoder_encode(keyEncoder, event, &out, out.count, &written)
        }
        if rc == GHOSTTY_OUT_OF_SPACE && written > out.count {
            out = [UInt8](repeating: 0, count: written)
            var retryWritten = 0
            let rc2 = utf8.withUnsafeBufferPointer { p -> GhosttyResult in
                ghostty_key_encoder_encode(keyEncoder, event, &out, out.count, &retryWritten)
            }
            written = rc2 == GHOSTTY_SUCCESS ? min(retryWritten, out.count) : 0
        } else if rc != GHOSTTY_SUCCESS {
            written = 0
        } else {
            written = min(written, out.count)
        }
        let bytes = Array(out[..<written])
        send(bytes)
        return bytes
    }

    /// Paste text, wrapped in bracketed-paste markers when the program asked for them.
    public func paste(_ text: String) {
        scrollToBottom()
        var mode = GhosttyTerminalModeConfig()
        mode.mode = ghostty_mode_new(2004, false)  // DEC private mode 2004: bracketed paste
        let bracketed = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS && mode.value
        var data = Array(text.utf8CString.dropLast())
        var out = [UInt8](repeating: 0, count: data.count + 32)
        var written = 0
        guard ghostty_paste_encode(&data, data.count, bracketed, &out, out.count, &written) == GHOSTTY_SUCCESS else { return }
        send(Array(out[..<written]))
    }

    // MARK: Mouse

    /// True while the program has asked for mouse events (vim with mouse on, htop, tmux...).
    /// The app then sends clicks to the program instead of selecting text.
    public var wantsMouse: Bool {
        var on = false
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &on) == GHOSTTY_SUCCESS && on
    }

    /// True while a full-screen program (vim, less, man) has the alternate screen.
    public var isAlternateScreen: Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) == GHOSTTY_SUCCESS
            && screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    /// Report a mouse event to the program in whatever format it asked for.
    /// Returns the bytes sent: empty when the program is not tracking that kind of event.
    @discardableResult
    public func mouse(_ input: MouseInput) -> [UInt8] {
        var event: GhosttyMouseEvent?
        guard ghostty_mouse_event_new(nil, &event) == GHOSTTY_SUCCESS else { return [] }
        defer { ghostty_mouse_event_free(event) }
        let action: GhosttyMouseAction
        switch input.action {
        case .press: action = GHOSTTY_MOUSE_ACTION_PRESS
        case .release: action = GHOSTTY_MOUSE_ACTION_RELEASE
        case .motion: action = GHOSTTY_MOUSE_ACTION_MOTION
        }
        ghostty_mouse_event_set_action(event, action)
        switch input.button {
        case .none: ghostty_mouse_event_clear_button(event)
        case .left: ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_LEFT)
        case .right: ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_RIGHT)
        case .middle: ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_MIDDLE)
        case .wheelUp: ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_FOUR)
        case .wheelDown: ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_FIVE)
        }
        ghostty_mouse_event_set_mods(event, GhosttyMods(input.modifiers.rawValue))
        ghostty_mouse_event_set_position(event, GhosttyMousePosition(x: input.x, y: input.y))

        // Wheel steps are press-only and do not count as a held button.
        let isWheel = input.button == .wheelUp || input.button == .wheelDown
        if !isWheel, input.action == .press { buttonsDown += 1 }
        if !isWheel, input.action == .release { buttonsDown = max(0, buttonsDown - 1) }
        var anyDown = buttonsDown > 0 || (input.action == .release && !isWheel)

        ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal)
        var size = GhosttyMouseEncoderSize()
        size.size = MemoryLayout<GhosttyMouseEncoderSize>.size
        size.screen_width = UInt32(cols * cellPixelSize.width); size.screen_height = UInt32(rows * cellPixelSize.height)
        size.cell_width = UInt32(cellPixelSize.width); size.cell_height = UInt32(cellPixelSize.height)
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &anyDown)

        var out = [UInt8](repeating: 0, count: 64)
        var written = 0
        guard ghostty_mouse_encoder_encode(mouseEncoder, event, &out, out.count, &written) == GHOSTTY_SUCCESS else { return [] }
        let bytes = Array(out[..<written])
        send(bytes)
        return bytes
    }

    // MARK: Size and scrollback

    public func resize(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        guard cols > 0, rows > 0, cols != self.cols || rows != self.rows else { return }
        self.cols = cols; self.rows = rows
        ghostty_terminal_resize(terminal, UInt16(cols), UInt16(rows), UInt32(cellWidth), UInt32(cellHeight))
        var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols),
                           ws_xpixel: UInt16(clamping: cols * cellWidth), ws_ypixel: UInt16(clamping: rows * cellHeight))
        _ = ioctl(master, TIOCSWINSZ, &size)  // the kernel sends the program SIGWINCH
        onChange?()
    }

    /// Scroll the view through scrollback. Negative is up (older), positive is down.
    public func scroll(lines: Int) {
        guard lines != 0 else { return }
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA
        behavior.value.delta = lines
        ghostty_terminal_scroll_viewport(terminal, behavior)
        onChange?()
    }

    public func scrollToBottom() {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM
        ghostty_terminal_scroll_viewport(terminal, behavior)
    }

    // MARK: Selection

    /// A reference to the cell at a position in the visible grid, clamped to the grid.
    private func gridRef(x: Int, y: Int) -> GhosttyGridRef? {
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_VIEWPORT
        point.value.coordinate = GhosttyPointCoordinate(x: UInt16(min(max(x, 0), cols - 1)), y: UInt32(min(max(y, 0), rows - 1)))
        var ref = GhosttyGridRef()
        return ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS ? ref : nil
    }

    private func setSelection(_ selection: inout GhosttySelection) {
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
        onChange?()
    }

    /// Select from one visible cell to another (either order), as a mouse drag does.
    ///
    /// shortcut: both ends are positions in the visible grid, so a drag cannot extend past
    /// the top or bottom edge and does not auto-scroll. Use the library's selection gesture
    /// API (selection.h) when that is wanted.
    public func select(from a: (x: Int, y: Int), to b: (x: Int, y: Int)) {
        guard let start = gridRef(x: a.x, y: a.y), let end = gridRef(x: b.x, y: b.y) else { return }
        var selection = GhosttySelection(start: start, end: end, rectangle: false)
        setSelection(&selection)
    }

    /// Select the word at a visible cell (double-click).
    public func selectWord(at p: (x: Int, y: Int)) {
        guard let ref = gridRef(x: p.x, y: p.y) else { return }
        var options = GhosttyTerminalSelectWordOptions()
        options.size = MemoryLayout<GhosttyTerminalSelectWordOptions>.size
        options.ref = ref
        var selection = GhosttySelection()
        if ghostty_terminal_select_word(terminal, &options, &selection) == GHOSTTY_SUCCESS { setSelection(&selection) }
    }

    /// Select the line at a visible cell (triple-click).
    public func selectLine(at p: (x: Int, y: Int)) {
        guard let ref = gridRef(x: p.x, y: p.y) else { return }
        var options = GhosttyTerminalSelectLineOptions()
        options.size = MemoryLayout<GhosttyTerminalSelectLineOptions>.size
        options.ref = ref
        var selection = GhosttySelection()
        if ghostty_terminal_select_line(terminal, &options, &selection) == GHOSTTY_SUCCESS { setSelection(&selection) }
    }

    public func selectAll() {
        var selection = GhosttySelection()
        if ghostty_terminal_select_all(terminal, &selection) == GHOSTTY_SUCCESS { setSelection(&selection) }
    }

    public func clearSelection() {
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
        onChange?()
    }

    /// Current working directory of the shell process running inside this PTY.
    public var workingDirectory: String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// Plain-text snapshot of the terminal's scrollback + visible screen (capped to `maxCharacters`).
    public func scrollbackText(maxCharacters: Int = 32768) -> String {
        guard var raw = formatTerminal(selection: nil, unwrap: false) else { return "" }
        while raw.hasSuffix("\n") || raw.hasSuffix("\r") { raw.removeLast() }
        guard raw.count > maxCharacters else { return raw }
        return String(raw.suffix(maxCharacters))
    }

    /// Replays saved scrollback lines directly into the terminal screen buffer without executing shell commands.
    /// Strips control characters other than `\n`, `\r`, and `\t` so untrusted workspaces cannot inject escape sequences.
    public func restoreScrollback(_ text: String) {
        let sanitized = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            let v = $0.value
            return (v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F)) || $0 == "\n" || $0 == "\r" || $0 == "\t"
        }))
        let trimmed = sanitized.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        let bytes = Array(normalized.utf8)
        ghostty_terminal_vt_write(terminal, bytes, bytes.count)
        onChange?()
    }

    /// The selected text, with soft-wrapped lines joined. nil when nothing is selected.
    public func selectedText() -> String? {
        var selection = GhosttySelection()
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS else { return nil }
        return formatTerminal(selection: selection, unwrap: true)
    }

    private func formatTerminal(selection: GhosttySelection?, unwrap: Bool) -> String? {
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var unwrapFlag = unwrap
        if var selection {
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection)
        }
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrapFlag)
        var out = [UInt8](repeating: 0, count: 1 << 16)
        var written = 0
        var result = ghostty_formatter_format_buf(formatter, &out, out.count, &written)
        if result == GHOSTTY_OUT_OF_SPACE {  // `written` is then the size needed
            out = [UInt8](repeating: 0, count: written)
            result = ghostty_formatter_format_buf(formatter, &out, out.count, &written)
        }
        guard result == GHOSTTY_SUCCESS else { return nil }
        return String(decoding: out[..<written], as: UTF8.self)
    }

    // MARK: Screen

    /// The visible grid, read from the library's render state.
    public func grid() -> TerminalGrid {
        var grid = TerminalGrid()
        guard ghostty_render_state_update(renderState, terminal) == GHOSTTY_SUCCESS,
              ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator) == GHOSTTY_SUCCESS
        else { return grid }
        grid.cols = cols
        var codepoints = [UInt32](repeating: 0, count: 16)
        while ghostty_render_state_row_iterator_next(rowIterator) {
            guard ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &rowCells) == GHOSTTY_SUCCESS else { break }
            var x = 0
            while ghostty_render_state_row_cells_next(rowCells), x < cols {
                var cell = TerminalCell()
                codepoints.withUnsafeMutableBufferPointer { p in
                    var g = GhosttyCodepointBuffer(ptr: p.baseAddress, cap: p.count, len: 0)
                    let r = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &g)
                    guard r == GHOSTTY_SUCCESS || r == GHOSTTY_OUT_OF_SPACE else { return }
                    for i in 0..<min(g.len, p.count) {
                        if let scalar = Unicode.Scalar(p[i]) { cell.text.unicodeScalars.append(scalar) }
                    }
                }
                var c = GhosttyColorRgb()
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &c) == GHOSTTY_SUCCESS {
                    cell.foreground = TerminalColor(c.r, c.g, c.b)
                }
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &c) == GHOSTTY_SUCCESS {
                    cell.background = TerminalColor(c.r, c.g, c.b)
                }
                var style = GhosttyStyle()
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style) == GHOSTTY_SUCCESS {
                    // Bit positions are the GHOSTTY_STYLE_FLAG_* macros in style.h, which
                    // Swift cannot import because they contain casts.
                    let f = style.flags
                    cell.inverse = f & (1 << 4) != 0
                    if f & (1 << 0) != 0 { cell.style.insert(.bold) }
                    if f & (1 << 1) != 0 { cell.style.insert(.italic) }
                    if f & (1 << 2) != 0 { cell.style.insert(.faint) }
                    if f & (1 << 5) != 0 { cell.style.insert(.invisible) }
                    if f & (1 << 6) != 0 { cell.style.insert(.strikethrough) }
                    if (f >> 8) & 0x7 != 0 { cell.style.insert(.underline) }  // any underline kind
                }
                var raw = GhosttyCell()
                var wide = GHOSTTY_CELL_WIDE_NARROW
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw) == GHOSTTY_SUCCESS,
                   ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide) == GHOSTTY_SUCCESS {
                    cell.width = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? 0 : 1
                }
                var selected = false
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &selected) == GHOSTTY_SUCCESS {
                    cell.selected = selected
                }
                grid.cells.append(cell)
                x += 1
            }
            // Keep rows rectangular even if the library hands back a short row mid-resize.
            if x < cols { grid.cells.append(contentsOf: Array(repeating: TerminalCell(), count: cols - x)) }
            grid.rows += 1
        }
        var cursor = GhosttyRenderStateCursor()
        cursor.size = MemoryLayout<GhosttyRenderStateCursor>.size
        if ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor) == GHOSTTY_SUCCESS,
           cursor.visible, cursor.viewport_has_value,
           Int(cursor.viewport_x) < grid.cols, Int(cursor.viewport_y) < grid.rows {
            grid.cursor = (Int(cursor.viewport_x), Int(cursor.viewport_y))
        }
        return grid
    }

    private static func ghosttyKey(_ key: KeyInput.Key) -> GhosttyKey {
        switch key {
        case .enter: return GHOSTTY_KEY_ENTER
        case .tab: return GHOSTTY_KEY_TAB
        case .backspace: return GHOSTTY_KEY_BACKSPACE
        case .escape: return GHOSTTY_KEY_ESCAPE
        case .delete: return GHOSTTY_KEY_DELETE
        case .space: return GHOSTTY_KEY_SPACE
        case .up: return GHOSTTY_KEY_ARROW_UP
        case .down: return GHOSTTY_KEY_ARROW_DOWN
        case .left: return GHOSTTY_KEY_ARROW_LEFT
        case .right: return GHOSTTY_KEY_ARROW_RIGHT
        case .home: return GHOSTTY_KEY_HOME
        case .end: return GHOSTTY_KEY_END
        case .pageUp: return GHOSTTY_KEY_PAGE_UP
        case .pageDown: return GHOSTTY_KEY_PAGE_DOWN
        case .function(let n) where (1...25).contains(n):
            return GhosttyKey(rawValue: GHOSTTY_KEY_F1.rawValue + .init(n - 1))
        case .character(let ch):
            guard let v = ch.lowercased().unicodeScalars.first?.value else { return GHOSTTY_KEY_UNIDENTIFIED }
            if (97...122).contains(v) { return GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + .init(v - 97)) }
            if (48...57).contains(v) { return GhosttyKey(rawValue: GHOSTTY_KEY_DIGIT_0.rawValue + .init(v - 48)) }
            return GHOSTTY_KEY_UNIDENTIFIED
        default: return GHOSTTY_KEY_UNIDENTIFIED
        }
    }
}
