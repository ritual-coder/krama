import AppKit
import KramaCode
import KramaCore
import KramaRender
import KramaWeb
import Metal

/// A file's code in a pane (KRAMA_SPEC.md Phase 3 step 7, `krm code`): a native text view laid
/// over the pane, coloured by Tree-sitter for GLSL. Cmd+S writes the file, and the shader
/// pane showing it reloads from it as it does for any save; that shader's compile error is
/// marked on its line and shown, in red, above the status line at the bottom of the text.
///
/// shortcut: a macOS text view over the Metal canvas rather than text drawn by the canvas,
/// so it is not drawn into recordings or outputs; move it into the canvas when those need it.
@MainActor
final class CodeEditor: NSObject, NSTextViewDelegate, NSTextFieldDelegate {
    let url: URL
    /// The text, placed over the pane by the canvas.
    let view = NSView()
    let textView: CodeTextView
    private let scroll = NSScrollView()
    /// The status line (saved or edited, or a warning) and the error line above it, laid over
    /// the bottom of the text with no background: each is the text over a copy drawn as an
    /// outline in the background colour, so it reads over code (KRAMA_SPEC.md: no boxes behind text).
    private let statusLine = (outline: OverlayLabel(labelWithString: ""), text: OverlayLabel(labelWithString: ""))
    private let errorLine = (outline: OverlayLabel(labelWithString: ""), text: OverlayLabel(labelWithString: ""))
    private let background: NSColor
    private let accent: NSColor
    /// Line numbers beside the text.
    private let ruler: LineNumberRuler
    /// The shader's picture shows behind the text (Settings › Appearance › Code over its shader).
    private(set) var overShader = false
    private let highlighter: GLSLHighlighter?
    private let webLanguage: WebCodeLanguage?
    private let colors: [GLSLHighlighter.Kind: NSColor]
    private let foreground: NSColor
    /// Changes not yet saved.
    private(set) var edited = false
    /// The file's change date when last read or written, to notice saves from elsewhere.
    private var stamp: Date?
    /// Set once Cmd+S was refused because the file changed on disk; the next Cmd+S overwrites.
    private var overwriteWarned = false
    /// The compile error of the shader showing this file.
    private(set) var error: String?
    private var timer: Timer?
    /// The keyboard went to this editor.
    var onFocus: (() -> Void)?
    /// The text half a second after typing stops, for the shader pane to show it live
    /// (KRAMA_SPEC.md Phase 3 step 7; the file is written only by Cmd+S).
    var onLiveText: ((String) -> Void)?
    var onSave: ((URL) -> Void)?
    private var liveTimer: Timer?
    /// The compile error of the shader showing this file, read twice a second.
    var errorSource: (() -> String?)?
    /// Seconds after typing stops before live compilation (and optional auto-save) triggers.
    var compileDelay: Double = 0.5
    /// Background opacity behind code when `overShader` is enabled (`0...0.9`).
    var overShaderDim: Double = 0.35 { didSet { applyOverShaderStyle() } }
    /// When true, saves automatically after the live-compile pause unless changed externally.
    var autoSave = false
    /// Ask an AI agent to rewrite/inspect this file (`Cmd+Shift+K` inline prompt bar).
    var onAskAgent: ((String) -> Void)?
    private let promptField = NSTextField()
    private let promptLine = NSView()
    private(set) var promptOpen = false

    static let glslExtensions: Set<String> = ["fs", "vs", "glsl", "frag", "vert", "metal"]
    static let colouredExtensions: Set<String> = ["fs", "vs", "glsl", "frag", "vert", "metal", "html", "htm", "css", "js", "mjs", "cjs", "json"]

    init(url: URL, config: KramaConfig) throws {
        self.url = url
        let text = try String(contentsOf: url, encoding: .utf8)
        let ext = url.pathExtension.lowercased()
        highlighter = Self.glslExtensions.contains(ext) ? try? GLSLHighlighter() : nil
        webLanguage = WebCodeLanguage.from(extension: ext)
        let t = config.terminal
        func color(_ c: KramaCore.RGBColor) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1) }
        foreground = color(t.foreground)
        background = color(t.background)
        accent = color(UIColors.accent(t))
        colors = Self.palette(dark: t.background.isDark)
        textView = CodeTextView(frame: .zero)
        ruler = LineNumberRuler(scrollView: scroll, orientation: .verticalRuler)
        super.init()
        ruler.colors = (color(t.foreground.mixed(with: t.background, 0.6)), background)

        textView.font = NSFont(name: t.fontFamily, size: t.fontSize) ?? .monospacedSystemFont(ofSize: t.fontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textColor = foreground
        textView.insertionPointColor = foreground
        textView.backgroundColor = color(t.background)
        textView.selectedTextAttributes = [.backgroundColor: color(t.selection)]
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        textView.delegate = self
        textView.onSave = { [weak self] in self?.save() }
        textView.onFocus = { [weak self] in self?.onFocus?() }

        scroll.documentView = textView
        scroll.hasVerticalRuler = true
        scroll.verticalRulerView = ruler
        scroll.rulersVisible = true
        ruler.clientView = textView
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ruler.needsDisplay = true }
        }
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = color(t.background)
        scroll.automaticallyAdjustsContentInsets = false
        view.addSubview(scroll)
        for label in [statusLine.outline, errorLine.outline, statusLine.text, errorLine.text] {  // outlines under both lines' letters
            label.lineBreakMode = .byTruncatingTail
            view.addSubview(label)  // over the text
        }
        errorLine.text.onClick = { [weak self] in self?.jumpToErrorLine() }

        promptField.isBezeled = false
        promptField.isBordered = false
        promptField.drawsBackground = false
        promptField.focusRingType = .none
        promptField.font = NSFont.systemFont(ofSize: 12)
        promptField.textColor = foreground
        promptField.placeholderAttributedString = NSAttributedString(
            string: "Ask agent about \(url.lastPathComponent) (Enter sends, Esc closes)…",
            attributes: [.foregroundColor: foreground.withAlphaComponent(0.55), .font: NSFont.systemFont(ofSize: 12)])
        promptField.target = self
        promptField.action = #selector(submitPrompt)
        promptField.delegate = self
        promptField.isHidden = true
        promptLine.wantsLayer = true
        promptLine.layer?.backgroundColor = foreground.withAlphaComponent(0.22).cgColor
        promptLine.isHidden = true
        view.addSubview(promptField)
        view.addSubview(promptLine)

        stamp = Self.changeDate(url)
        compileDelay = config.codeCompileDelay
        overShaderDim = config.codeOverShaderDim
        colour()
        showStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Stop watching; the canvas removes `view`.
    func close() {
        timer?.invalidate()
        liveTimer?.invalidate()
        view.removeFromSuperview()
    }

    /// Lay out the text in `frame` (view points), the status and error lines over its bottom.
    func place(_ frame: NSRect) {
        view.frame = frame
        layoutPromptAndScroll()
        layoutLines()
    }

    private func layoutPromptAndScroll() {
        let size = view.bounds.size
        if promptOpen {
            let barHeight: CGFloat = 28
            promptField.frame = NSRect(x: 8, y: max(0, size.height - barHeight + 4), width: max(0, size.width - 16), height: 20)
            promptLine.frame = NSRect(x: 0, y: max(0, size.height - barHeight), width: size.width, height: 1)
            scroll.frame = NSRect(x: 0, y: 0, width: size.width, height: max(0, size.height - barHeight))
        } else {
            scroll.frame = NSRect(origin: .zero, size: size)
        }
    }

    /// Toggle the inline `Cmd+Shift+K` agent prompt bar above the code.
    func togglePrompt() {
        promptOpen.toggle()
        promptField.isHidden = !promptOpen
        promptLine.isHidden = !promptOpen
        layoutPromptAndScroll()
        layoutLines()
        if promptOpen {
            promptField.stringValue = ""
            view.window?.makeFirstResponder(promptField)
        } else {
            view.window?.makeFirstResponder(textView)
        }
    }

    @objc private func submitPrompt() {
        let query = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if promptOpen { togglePrompt() }
        guard !query.isEmpty else { return }
        onAskAgent?(query)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), promptOpen {
            togglePrompt()
            return true
        }
        return false
    }

    /// The status line at the bottom, the error line above it when there is one. The text can
    /// scroll up past them (a bottom inset), and the scroll bar still runs to the bottom.
    private func layoutLines() {
        let height: CGFloat = 16, width = max(view.bounds.width - 12 - 16, 0)  // clear of the scroll bar
        var y: CGFloat = 4
        for line in [statusLine, errorLine] where !line.text.isHidden {
            line.outline.frame = NSRect(x: 6, y: y, width: width, height: height)
            line.text.frame = line.outline.frame
            y += height
        }
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: y + 2, right: 0)
        scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -(y + 2), right: 0)
    }

    private func show(_ line: (outline: OverlayLabel, text: OverlayLabel), _ string: String, _ color: NSColor) {
        let font = NSFont.systemFont(ofSize: 11)
        line.text.attributedStringValue = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        line.outline.attributedStringValue = NSAttributedString(string: string, attributes: [  // a positive width: outline only
            // Wide, in the editor's own colour, it clears the code around the words; over the
            // shader's picture that would show as a block, so there it is a thin edge.
            .font: font, .strokeWidth: overShader ? 14 : 110, .strokeColor: background])
        line.text.isHidden = string.isEmpty
        line.outline.isHidden = string.isEmpty
    }

    /// Apply transparent background + optional dimming when `overShader` is on.
    private func applyOverShaderStyle() {
        view.wantsLayer = overShader
        view.layer?.backgroundColor = overShader
            ? background.withAlphaComponent(min(max(overShaderDim, 0), 0.9)).cgColor
            : NSColor.clear.cgColor
    }

    /// Show the shader's picture behind the text, or the editor's own background.
    func setOverShader(_ on: Bool) {
        guard on != overShader else { return }
        overShader = on
        textView.drawsBackground = !on
        scroll.drawsBackground = !on
        scroll.contentView.drawsBackground = !on
        ruler.overShader = on
        applyOverShaderStyle()
        colour()
        showStatus()
    }

    func textDidChange(_ notification: Notification) {
        ruler.needsDisplay = true
        edited = true
        closeWarned = false
        colour()
        showStatus()
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, compileDelay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onLiveText?(self.textView.string)
                if self.autoSave, self.edited, Self.changeDate(self.url) == self.stamp {
                    self.save()
                }
            }
        }
    }

    /// Cmd+S: write the file. If it changed on disk since it was read (an agent or another
    /// editor saved it), the first Cmd+S only warns, so that change is not lost unseen.
    func save() {
        if Self.changeDate(url) != stamp, !overwriteWarned {
            overwriteWarned = true
            showStatus("Changed on disk: Cmd+S again overwrites", color: .systemOrange)
            return
        }
        do {
            try textView.string.write(to: url, atomically: true, encoding: .utf8)
            stamp = Self.changeDate(url)
            edited = false; overwriteWarned = false
            showStatus()
            onSave?(url)
        } catch {
            showStatus("Could not save: \(error.localizedDescription)", color: .systemRed)
        }
    }

    /// Warn once instead of closing with unsaved changes; true when it may close.
    private var closeWarned = false
    func mayClose() -> Bool {
        guard edited, !closeWarned else { return true }
        closeWarned = true
        showStatus("Unsaved: Cmd+S saves, close again drops", color: .systemOrange)
        return false
    }

    private func tick() {
        let now = Self.changeDate(url)
        if now != stamp, !edited, let text = try? String(contentsOf: url, encoding: .utf8) {
            // Saved from elsewhere (the terminal, an agent) and nothing typed here: show it.
            let selection = textView.selectedRange()
            textView.string = text
            textView.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
            stamp = now
            colour()
        }
        let newError = errorSource?() ?? nil
        if newError != error { error = newError; colour(); showStatus() }
    }

    /// Colour the text and mark the error's line (display-only attributes: no undo steps).
    private func colour() {
        guard let layout = textView.layoutManager else { return }
        let text = textView.string as NSString, all = NSRange(location: 0, length: text.length)
        // Over the shader's picture: a tight edge in the background colour around each letter
        // (not a box), so the code reads on any picture. Not an undo step.
        if let storage = textView.textStorage {
            storage.beginEditing()
            if overShader {
                let edge = NSShadow()
                edge.shadowColor = background
                edge.shadowBlurRadius = 1.5
                edge.shadowOffset = .zero
                storage.addAttribute(.shadow, value: edge, range: all)
            } else {
                storage.removeAttribute(.shadow, range: all)
            }
            storage.endEditing()
        }
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        let syntaxSpans = highlighter?.spans(textView.string) ?? webLanguage.map { WebCodeHighlighter.spans(textView.string, language: $0) } ?? []
        for span in syntaxSpans {
            if let c = colors[span.kind] { layout.addTemporaryAttribute(.foregroundColor, value: c, forCharacterRange: span.range) }
        }
        if let n = error.flatMap(Self.errorLine), n >= 1 {
            var start = 0, line = 1
            while line < n, start < text.length {
                start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0))); line += 1
            }
            if line == n, start <= text.length {
                let range = text.lineRange(for: NSRange(location: min(start, text.length), length: 0))
                layout.addTemporaryAttribute(.backgroundColor, value: NSColor.systemRed.withAlphaComponent(0.3), forCharacterRange: range)
            }
        }
    }

    private func showStatus(_ message: String? = nil, color: NSColor? = nil) {
        let line = message ?? (edited ? "● \(url.lastPathComponent) · edited — Cmd+S saves" : "\(url.lastPathComponent) · saved")
        let defaultColor = edited ? accent : (foreground.blended(withFraction: 0.4, of: background) ?? foreground)
        show(statusLine, line, color ?? defaultColor)
        let errText = error.map { Self.errorLine($0) != nil ? "\($0) (click to jump)" : $0 } ?? ""
        show(errorLine, errText, NSColor(srgbRed: 1, green: 0.42, blue: 0.42, alpha: 1))
        layoutLines()
    }

    private func jumpToErrorLine() {
        guard let n = error.flatMap(Self.errorLine), n >= 1 else { return }
        let text = textView.string as NSString
        var start = 0, line = 1
        while line < n, start < text.length {
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
            line += 1
        }
        guard start <= text.length else { return }
        let range = NSRange(location: min(start, text.length), length: 0)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.window?.makeFirstResponder(textView)
    }

    /// The line number in "line 12: ..." (how the shader pane reports errors).
    static func errorLine(_ text: String) -> Int? {
        guard text.hasPrefix("line ") else { return nil }
        return Int(text.dropFirst(5).prefix { $0.isNumber })
    }

    private static func changeDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func palette(dark: Bool) -> [GLSLHighlighter.Kind: NSColor] {
        func c(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return dark
            ? [.keyword: c(0xFF7AB2), .type: c(0x6BDFFF), .function: c(0xFFD866), .number: c(0xD9C97C),
               .string: c(0xA8E07A), .comment: c(0x7F8C98), .constant: c(0xFFA14F)]
            : [.keyword: c(0xAD3DA4), .type: c(0x0B6E99), .function: c(0x7A5A00), .number: c(0x1C00CF),
               .string: c(0x2E7D32), .comment: c(0x707F8C), .constant: c(0xB35C00)]
    }
}

/// The editor's text view: File > Save (Cmd+S) reaches it while it has the keyboard, and
/// taking the keyboard tells the canvas.
final class CodeTextView: NSTextView {
    var onSave: (() -> Void)?
    var onFocus: (() -> Void)?
    var onDropFiles: (([URL], NSPoint) -> Bool)?

    @objc func saveCode(_ sender: Any?) { onSave?() }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocus?() }
        return took
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onDropFiles != nil, !WebPaneView.droppedFileURLs(from: sender).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onDropFiles != nil, !WebPaneView.droppedFileURLs(from: sender).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onDropFiles != nil, !WebPaneView.droppedFileURLs(from: sender).isEmpty { return true }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let onDropFiles {
            let urls = WebPaneView.droppedFileURLs(from: sender)
            if !urls.isEmpty {
                return onDropFiles(urls, sender.draggingLocation)
            }
        }
        return super.performDragOperation(sender)
    }
}

/// A line of text laid over the code: clicks go through unless `onClick` is set.
final class OverlayLabel: NSTextField {
    var onClick: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        (onClick != nil && !isHidden) ? super.hitTest(point) : nil
    }
    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }
    override func resetCursorRects() {
        if onClick != nil && !isHidden { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

/// Line numbers for each line of the file (not each wrapped row), in a dim colour; no
/// background of its own over the shader's picture.
final class LineNumberRuler: NSRulerView {
    var colors: (text: NSColor, background: NSColor) = (.secondaryLabelColor, .textBackgroundColor)
    var overShader = false { didSet { needsDisplay = true } }

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = 34
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        if !overShader { colors.background.setFill(); bounds.fill() }
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = clientView as? NSTextView, let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        let text = textView.string as NSString
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var line = 1
        text.enumerateSubstrings(in: NSRange(location: 0, length: chars.location), options: [.byLines, .substringNotRequired]) { _, _, _, _ in line += 1 }
        let font = NSFont.monospacedDigitSystemFont(ofSize: max((textView.font?.pointSize ?? 12) - 2, 9), weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colors.text]
        var index = chars.location
        repeat {
            let glyph = layout.glyphIndexForCharacter(at: min(index, max(text.length - 1, 0)))
            var rowRect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            if index >= text.length, text.length > 0 { rowRect = layout.extraLineFragmentRect }
            let y = convert(NSPoint(x: 0, y: rowRect.minY + textView.textContainerInset.height), from: textView).y
            let label = "\(line)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 6, y: y + (rowRect.height - size.height) / 2), withAttributes: attributes)
            line += 1
            index = NSMaxRange(text.lineRange(for: NSRange(location: min(index, text.length), length: 0)))
        } while index < NSMaxRange(chars)
    }
}

/// The canvas node behind an editor pane. Its text view covers it; with code over the shader
/// on, it shows that shader's picture (`picture`) behind the text.
final class CodePane: CanvasNode {
    let id: NodeID
    init(id: NodeID) { self.id = id }
    var picture: (() -> MTLTexture?)?
    var outputTexture: MTLTexture? { picture?() }
    var needsRender: Bool { false }
    func render(_ commandBuffer: MTLCommandBuffer) {}
}
