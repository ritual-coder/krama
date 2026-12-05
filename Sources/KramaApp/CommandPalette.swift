import AppKit
import KramaCore

/// Centered `Cmd+K` command palette floating over the canvas (`KRAMA_SPEC.md` Phase 4 step 9):
/// searches open/minimized panes, selected pane settings (inline value after a space), all
/// `krm` commands, and app toggles. Styled with the active theme and no rounded boxes.
@MainActor
final class CommandPalette: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    struct Item {
        var title: String
        var detail: String
        var badge: String
        var run: (String) -> Void
    }

    var onClose: (() -> Void)?
    var liveSearchProvider: ((String) -> [Item])?

    private let field = NSTextField()
    private let fieldBox = NSView()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let hint = NSTextField(labelWithString: "↑↓ navigate · ↵ run · esc close")

    private var allItems: [Item] = []
    private var results: [Item] = []
    private var textColor = NSColor.labelColor
    private var dimColor = NSColor.secondaryLabelColor
    private var accentColor = NSColor.controlAccentColor
    private var secondaryColor = NSColor.systemTeal
    private var chassisColor = NSColor.windowBackgroundColor
    private var raisedColor = NSColor.controlBackgroundColor
    private var lineColor = NSColor.separatorColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1.5
        layer?.cornerRadius = 6

        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 14, weight: .regular)
        field.delegate = self

        fieldBox.wantsLayer = true
        fieldBox.layer?.borderWidth = 1
        fieldBox.layer?.cornerRadius = 4

        let col = NSTableColumn(identifier: .init("item"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 36
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(rowActivated)

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true

        hint.font = .systemFont(ofSize: 10)
        hint.alignment = .right

        [fieldBox, field, scroll, hint].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func applyTheme(_ config: KramaConfig, darkMode: Bool) {
        let pal = config.theme.palette(terminal: config.terminal, darkMode: config.theme == .system ? darkMode : config.terminal.background.isDark)
        applyPalette(pal)
    }

    func applyTheme(_ t: KramaConfig.Terminal) {
        applyPalette(Theme.custom.palette(terminal: t, darkMode: t.background.isDark))
    }

    private func applyPalette(_ pal: Theme.Palette) {
        func ns(_ c: KramaCore.RGBColor) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1) }
        appearance = NSAppearance(named: pal.isDark ? .darkAqua : .aqua)
        chassisColor = ns(pal.chassis)
        raisedColor = ns(pal.raised)
        lineColor = ns(pal.line)
        textColor = ns(pal.text)
        dimColor = ns(pal.dim)
        accentColor = ns(pal.accent)
        secondaryColor = ns(pal.secondaryAccent)
        layer?.backgroundColor = ns(pal.panel).cgColor
        layer?.borderColor = ns(pal.accent.mixed(with: pal.line, 0.45)).cgColor
        fieldBox.layer?.backgroundColor = chassisColor.cgColor
        fieldBox.layer?.borderColor = lineColor.cgColor
        field.textColor = textColor
        field.placeholderAttributedString = NSAttributedString(
            string: "Type a command, pane, or setting…",
            attributes: [.foregroundColor: ns(pal.faint),
                         .font: field.font ?? .systemFont(ofSize: 14)])
        hint.textColor = dimColor
        table.reloadData()
    }

    func open(items: [Item]) {
        allItems = items
        field.stringValue = ""
        filter("")
        isHidden = false
        needsLayout = true
        window?.makeFirstResponder(field)
    }

    func close() {
        isHidden = true
        onClose?()
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 12
        let w = max(0, bounds.width - 2 * pad)
        fieldBox.frame = NSRect(x: pad, y: bounds.height - 42, width: w, height: 30)
        field.frame = NSRect(x: pad + 8, y: fieldBox.frame.minY + 4, width: max(0, w - 16), height: 22)
        hint.frame = NSRect(x: pad, y: 6, width: w, height: 14)
        scroll.frame = NSRect(x: 0, y: 24, width: bounds.width, height: max(0, fieldBox.frame.minY - 30))
        table.tableColumns.first?.width = scroll.contentSize.width
    }

    /// Filter items by query tokens; if a command/setting matches the first token, trailing tokens
    /// are passed along as `argument` when executed.
    private func filter(_ raw: String) {
        let query = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty {
            results = allItems + (liveSearchProvider?("") ?? [])
        } else {
            let head = query.split(separator: " ", maxSplits: 1).first.map(String.init) ?? query
            let baseMatches = allItems.filter { item in
                let haystack = (item.title + " " + item.detail + " " + item.badge).lowercased()
                return query.split(separator: " ").allSatisfy { haystack.contains($0) }
                    || haystack.contains(head)
            }
            let liveMatches = liveSearchProvider?(raw) ?? []
            results = baseMatches + liveMatches
        }
        table.reloadData()
        if !results.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    private func trailingArgument(for item: Item) -> String {
        let raw = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let space = raw.firstIndex(of: " ") else { return "" }
        let prefix = raw[..<space].lowercased()
        let titleHead = item.title.split(separator: " ").first.map { $0.lowercased() } ?? ""
        if item.title.lowercased().hasPrefix(prefix) || prefix == titleHead {
            return raw[raw.index(after: space)...].trimmingCharacters(in: .whitespaces)
        }
        return ""
    }

    @objc private func rowActivated() { runSelected() }

    private func runSelected() {
        let row = table.selectedRow >= 0 ? table.selectedRow : 0
        guard results.indices.contains(row) else { close(); return }
        let item = results[row]
        let arg = trailingArgument(for: item)
        isHidden = true
        item.run(arg)
        onClose?()
    }

    func controlTextDidChange(_ obj: Notification) { filter(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)):
            guard !results.isEmpty else { return true }
            let next = max(0, (table.selectedRow <= 0 ? 0 : table.selectedRow - 1))
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        case #selector(NSResponder.moveDown(_:)):
            guard !results.isEmpty else { return true }
            let next = min(results.count - 1, max(0, table.selectedRow) + 1)
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            runSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        default:
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard results.indices.contains(row) else { return nil }
        let item = results[row]
        let cell = (tableView.makeView(withIdentifier: PaletteCell.identifier, owner: nil) as? PaletteCell) ?? PaletteCell()
        let selected = tableView.selectedRow == row
        cell.title.stringValue = item.title
        cell.detail.stringValue = item.detail
        cell.badge.stringValue = item.badge
        cell.title.textColor = selected ? accentColor : textColor
        cell.detail.textColor = dimColor
        cell.badge.textColor = selected ? accentColor : dimColor
        cell.layer?.backgroundColor = (selected ? raisedColor : .clear).cgColor
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.enumerateAvailableRowViews { view, row in
            guard let cell = view.view(atColumn: 0) as? PaletteCell else { return }
            let selected = table.selectedRow == row
            cell.title.textColor = selected ? accentColor : textColor
            cell.badge.textColor = selected ? accentColor : dimColor
            cell.layer?.backgroundColor = (selected ? raisedColor : .clear).cgColor
        }
    }
}

private final class PaletteCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("palette-item")
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let badge = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 10)
        detail.lineBreakMode = .byTruncatingTail
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        badge.alignment = .right
        [title, detail, badge].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let pad: CGFloat = 14, badgeW: CGFloat = 76
        badge.frame = NSRect(x: bounds.width - pad - badgeW, y: (bounds.height - 14) / 2, width: badgeW, height: 14)
        let leftW = max(0, badge.frame.minX - pad - 8)
        title.frame = NSRect(x: pad, y: bounds.height / 2, width: leftW, height: 16)
        detail.frame = NSRect(x: pad, y: bounds.height / 2 - 14, width: leftW, height: 13)
    }
}
