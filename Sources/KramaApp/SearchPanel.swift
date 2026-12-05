import AppKit
import AVFoundation
import ImageIO
import KramaCore

/// A sidebar that finds images, video, audio and documents by name through Spotlight, the index macOS
/// already keeps, so Krama builds no index of its own. Results can be dragged onto the
/// canvas (to preview), into a terminal with Option held (to type the path), or into any
/// app that takes files. Double-click previews.
@MainActor
final class SearchPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate,
                         NSCollectionViewDataSource, NSCollectionViewDelegate {
    enum Category: String, CaseIterable {
        case all = "ALL", shaders = "SHADERS", media = "MEDIA", docs = "DOCS", models = "3D"

        func matches(_ url: URL) -> Bool {
            let ext = url.pathExtension.lowercased()
            switch self {
            case .all: return true
            case .shaders: return ["fs", "vs", "glsl", "frag", "vert", "metal"].contains(ext)
            case .media: return ["png", "jpg", "jpeg", "gif", "webp", "tiff", "tif", "bmp", "heic",
                                 "mov", "mp4", "m4v", "wav", "mp3", "aiff", "aif", "m4a", "flac", "aac", "caf"].contains(ext)
            case .docs: return ["pdf", "md", "markdown", "txt", "text", "html", "htm", "css", "js", "mjs", "cjs", "json"].contains(ext)
            case .models: return ["usd", "usdz", "usda", "usdc", "obj", "abc", "gltf", "glb", "ply", "stl"].contains(ext)
            }
        }
    }

    var onOpen: ((URL) -> Void)?
    var onClose: (() -> Void)?
    let field = NSSearchField()
    private(set) var results: [URL] = []
    private var rawResults: [URL] = []
    private(set) var category: Category = .all
    private var filterButtons: [NSButton] = []

    private let table = NSTableView()
    private let scroll = NSScrollView()
    /// The same results as a grid of thumbnails (KRAMA_SPEC.md Phase 3b step 5), switched
    /// with the button beside the field.
    private let grid = NSCollectionView()
    private let gridLayout = NSCollectionViewFlowLayout()
    private let gridScroll = NSScrollView()
    private let modeButton = NSButton()
    private(set) var showsGrid = false
    private let status = NSTextField(labelWithString: "Type part of a file name")
    private let divider = NSView()
    /// Recessed chassis well framing the search field (Option 1A/1B).
    private let fieldBox = NSView()
    private var textColor = NSColor.labelColor, dimTextColor = NSColor.secondaryLabelColor, accentColor = NSColor.controlAccentColor
    private var chassisColor = NSColor.windowBackgroundColor, raisedColor = NSColor.controlBackgroundColor, lineColor = NSColor.separatorColor
    private var catShaderColor = NSColor.systemCyan, catVideoColor = NSColor.systemBlue, catImageColor = NSColor.systemPink, catAudioColor = NSColor.systemGreen, catDocColor = NSColor.systemGray

    /// Follow the theme's 4-tier studio surface palette and semantic file category accents.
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
        dimTextColor = ns(pal.dim)
        accentColor = ns(pal.accent)
        catShaderColor = ns(pal.catShader)
        catVideoColor = ns(pal.catVideo)
        catImageColor = ns(pal.catImage)
        catAudioColor = ns(pal.catAudio)
        catDocColor = ns(pal.catDocument)
        layer?.backgroundColor = ns(pal.panel).cgColor
        divider.layer?.backgroundColor = lineColor.cgColor
        fieldBox.layer?.backgroundColor = chassisColor.cgColor
        fieldBox.layer?.borderColor = lineColor.cgColor
        fieldBox.layer?.borderWidth = 1
        fieldBox.layer?.cornerRadius = 4
        status.textColor = dimTextColor
        field.textColor = textColor
        field.placeholderAttributedString = NSAttributedString(string: Self.hint, attributes: [
            .foregroundColor: ns(pal.faint), .font: field.font ?? .systemFont(ofSize: 12)])
        reloadResults()
        updateModeButton()
        updateFilterButtons()
    }
    private static let hint = "Search shaders, media, documents"
    private let query = NSMetadataQuery()
    private var thumbnails: [URL: NSImage] = [:]
    private var loading: Set<URL> = []
    private static let limit = 300

    /// - Parameter scopes: where to search; NSMetadataQueryUserHomeScope for the home folder.
    init(scopes: [Any]) {
        super.init(frame: .zero)
        wantsLayer = true
        divider.wantsLayer = true
        fieldBox.wantsLayer = true
        // Borderless field inside our custom recessed chassis well.
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none

        field.placeholderString = Self.hint
        field.delegate = self
        field.target = self
        field.action = #selector(fieldChanged)
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail

        let column = NSTableColumn(identifier: .init("file"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 46
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none  // the chosen row shows in the accent colour, not on a box
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // A thin scroller over the list, shown only while scrolling: no grey track by the edge line.
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        // macOS puts the system's style back when a mouse is plugged in or the setting changes.
        NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scroll.scrollerStyle = .overlay }
        }
        gridLayout.itemSize = NSSize(width: 100, height: 80)  // set to the panel's width in layout()
        gridLayout.minimumInteritemSpacing = 6
        gridLayout.minimumLineSpacing = 8
        gridLayout.sectionInset = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        grid.collectionViewLayout = gridLayout
        grid.backgroundColors = [.clear]
        grid.isSelectable = true
        grid.dataSource = self
        grid.delegate = self
        grid.register(GridItem.self, forItemWithIdentifier: GridItem.identifier)
        grid.setDraggingSourceOperationMask(.copy, forLocal: true)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        gridScroll.documentView = grid
        gridScroll.hasVerticalScroller = true
        gridScroll.drawsBackground = false
        gridScroll.scrollerStyle = .overlay
        gridScroll.autohidesScrollers = true
        gridScroll.isHidden = true
        modeButton.isBordered = false
        modeButton.imagePosition = .imageOnly
        modeButton.target = self
        modeButton.action = #selector(toggleMode)
        modeButton.toolTip = "Toggle Spotlight Grid / List view"
        modeButton.setAccessibilityLabel("Show as grid or list")
        updateModeButton()
        [fieldBox, field, modeButton, status, scroll, gridScroll, divider].forEach(addSubview)
        for (index, cat) in Category.allCases.enumerated() {
            let button = NSButton(title: cat.rawValue, target: self, action: #selector(filterClicked(_:)))
            button.tag = index
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 4
            button.layer?.borderWidth = 1
            button.setButtonType(.momentaryPushIn)
            filterButtons.append(button)
            addSubview(button)
        }
        updateFilterButtons()

        query.searchScopes = scopes
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)]
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.collectResults() }
            }
        }
        showDefaultFiles()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let margin: CGFloat = 10, w = bounds.width - 2 * margin
        fieldBox.frame = NSRect(x: margin, y: bounds.height - margin - 26, width: w - 26, height: 26)
        field.frame = NSRect(x: margin + 4, y: fieldBox.frame.minY + 3, width: max(0, fieldBox.frame.width - 8), height: 20)
        modeButton.frame = NSRect(x: margin + w - 22, y: fieldBox.frame.minY + 3, width: 20, height: 20)
        var fx = margin
        let fy = fieldBox.frame.minY - 24
        for button in filterButtons {
            let bw = ceil(button.intrinsicContentSize.width) + 10
            button.frame = NSRect(x: fx, y: fy, width: bw, height: 18)
            fx += bw + 5
        }
        status.frame = NSRect(x: margin, y: fy - 19, width: w, height: 16)
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width - 1, height: max(0, status.frame.minY - 4))
        gridScroll.frame = scroll.frame
        fitGridCards()
        divider.frame = NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
        table.tableColumns.first?.width = scroll.contentSize.width
    }

    // MARK: Searching

    @objc private func filterClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Category.allCases.count else { return }
        category = Category.allCases[sender.tag]
        updateFilterButtons()
        applyCategoryFilter()
    }

    private func filterTint(for cat: Category) -> NSColor {
        switch cat {
        case .all: accentColor
        case .shaders: catShaderColor
        case .media: catVideoColor
        case .docs: catDocColor
        case .models: accentColor
        }
    }

    private func fileCategoryColor(for url: URL) -> NSColor {
        let ext = url.pathExtension.lowercased()
        if Category.shaders.matches(url) { return catShaderColor }
        if Category.models.matches(url) { return accentColor }
        if ["png", "jpg", "jpeg", "gif", "webp", "tiff", "tif", "bmp", "heic"].contains(ext) { return catImageColor }
        if ["wav", "mp3", "aiff", "aif", "m4a", "flac", "aac", "caf", "pd"].contains(ext) { return catAudioColor }
        if Category.media.matches(url) { return catVideoColor }
        if Category.docs.matches(url) { return catDocColor }
        return dimTextColor
    }

    private func updateFilterButtons() {
        let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        for (index, button) in filterButtons.enumerated() where index < Category.allCases.count {
            let cat = Category.allCases[index]
            let active = (cat == category)
            let tint = filterTint(for: cat)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: active ? tint : dimTextColor
            ]
            button.attributedTitle = NSAttributedString(string: cat.rawValue, attributes: attrs)
            button.layer?.backgroundColor = (active ? tint.withAlphaComponent(0.16) : chassisColor).cgColor
            button.layer?.borderColor = (active ? tint : lineColor).cgColor
        }
    }

    @objc private func fieldChanged() { search(field.stringValue) }

    func search(_ text: String) {
        query.stop()
        let term = text.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else {
            showDefaultFiles()
            return
        }
        let kinds = NSPredicate(format: "(kMDItemContentTypeTree == 'public.image') || (kMDItemContentTypeTree == 'public.movie') || (kMDItemContentTypeTree == 'public.audio') || (kMDItemContentTypeTree == 'com.adobe.pdf') || (kMDItemContentTypeTree == 'public.plain-text') || (kMDItemContentTypeTree == 'net.daringfireball.markdown') || (kMDItemContentTypeTree == 'public.html') || (kMDItemContentTypeTree == 'public.json') || (kMDItemFSName LIKE[cd] '*.fs') || (kMDItemFSName LIKE[cd] '*.vs') || (kMDItemFSName LIKE[cd] '*.glsl') || (kMDItemFSName LIKE[cd] '*.frag') || (kMDItemFSName LIKE[cd] '*.vert') || (kMDItemFSName LIKE[cd] '*.metal') || (kMDItemFSName LIKE[cd] '*.html') || (kMDItemFSName LIKE[cd] '*.htm') || (kMDItemFSName LIKE[cd] '*.css') || (kMDItemFSName LIKE[cd] '*.js') || (kMDItemFSName LIKE[cd] '*.mjs') || (kMDItemFSName LIKE[cd] '*.json') || (kMDItemFSName LIKE[cd] '*.usd') || (kMDItemFSName LIKE[cd] '*.usdz') || (kMDItemFSName LIKE[cd] '*.usda') || (kMDItemFSName LIKE[cd] '*.usdc') || (kMDItemFSName LIKE[cd] '*.obj') || (kMDItemFSName LIKE[cd] '*.abc') || (kMDItemFSName LIKE[cd] '*.gltf') || (kMDItemFSName LIKE[cd] '*.glb') || (kMDItemFSName LIKE[cd] '*.ply') || (kMDItemFSName LIKE[cd] '*.stl')")
        let escaped = term
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "?", with: "\\?")
        let name = NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*\(escaped)*")
        query.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [kinds, name])
        status.stringValue = "Searching…"
        query.start()
    }

    private func showDefaultFiles() {
        var dirs: [URL] = []
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        dirs.append(cwd.appendingPathComponent("examples"))
        dirs.append(cwd)
        if var url = Bundle.main.executableURL?.deletingLastPathComponent() {
            for _ in 0..<5 {
                let candidate = url.appendingPathComponent("examples")
                if FileManager.default.fileExists(atPath: candidate.path) { dirs.append(candidate) }
                url.deleteLastPathComponent()
            }
        }
        var seen: Set<String> = []
        var found: [URL] = []
        for dir in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let path = url.standardizedFileURL.path
                guard !seen.contains(path), CanvasView.previewKind(for: url) != nil, FileManager.default.isReadableFile(atPath: path) else { continue }
                seen.insert(path)
                found.append(url)
                if found.count == Self.limit { break }
            }
            if found.count == Self.limit { break }
        }
        rawResults = found
        applyCategoryFilter()
    }

    private func collectResults() {
        query.disableUpdates()
        defer { query.enableUpdates() }
        var found: [URL] = []
        for index in 0..<query.resultCount {
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            // shortcut: app support files and hidden folders are skipped by path, so the
            // thousands of icons under ~/Library do not bury your own files.
            if path.contains("/Library/") || path.contains("/.") { continue }
            found.append(URL(fileURLWithPath: path))
            if found.count == Self.limit { break }
        }
        rawResults = found
        applyCategoryFilter()
    }

    private func applyCategoryFilter() {
        results = rawResults.filter { category.matches($0) }
        reloadResults()
        let emptyTerm = field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        if emptyTerm {
            status.stringValue = results.isEmpty
                ? (rawResults.isEmpty ? "Type part of a file name" : "No matching \(category.rawValue.lowercased()) in workspace")
                : "Workspace & examples (\(results.count))"
        } else {
            status.stringValue = results.isEmpty ? "No matching files"
                : results.count == Self.limit ? "First \(Self.limit) files, newest first" : "\(results.count) files, newest first"
        }
    }

    // MARK: Keyboard

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):  // Esc
            if field.stringValue.isEmpty { onClose?() } else { field.stringValue = ""; search("") }
            return true
        case #selector(NSResponder.moveDown(_:)):
            guard !results.isEmpty else { return false }
            if showsGrid {
                let current = grid.selectionIndexPaths.first?.item ?? -1
                let next = min(max(current + 1, 0), results.count - 1)
                grid.selectionIndexPaths = [IndexPath(item: next, section: 0)]
            } else {
                let next = min(max(table.selectedRow + 1, 0), results.count - 1)
                table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                table.scrollRowToVisible(next)
            }
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard !results.isEmpty else { return false }
            if showsGrid {
                let current = grid.selectionIndexPaths.first?.item ?? 0
                let prev = max(current - 1, 0)
                grid.selectionIndexPaths = [IndexPath(item: prev, section: 0)]
            } else {
                let prev = table.selectedRow <= 0 ? 0 : table.selectedRow - 1
                table.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
                table.scrollRowToVisible(prev)
            }
            return true
        case #selector(NSResponder.insertNewline(_:)):    // Enter previews the selected or first result
            let row = showsGrid ? (grid.selectionIndexPaths.first?.item ?? -1) : table.selectedRow
            let target = (row >= 0 && row < results.count) ? results[row] : results.first
            target.map { onOpen?($0) }
            return true
        default:
            return false
        }
    }

    @objc private func openClicked() {
        guard table.clickedRow >= 0, table.clickedRow < results.count else { return }
        onOpen?(results[table.clickedRow])
    }

    // MARK: List or grid

    /// The grid is filled only while it shows: hidden, it may have no width yet, and cards
    /// wider than the grid are undefined for its layout (macOS logs a warning).
    private func reloadResults() {
        table.reloadData()
        if showsGrid { grid.reloadData() }
    }

    func setShowsGrid(_ on: Bool) {
        guard showsGrid != on else { return }
        toggleMode()
    }

    @objc func toggleMode() {
        showsGrid.toggle()
        scroll.isHidden = showsGrid
        gridScroll.isHidden = !showsGrid
        updateModeButton()
        layoutSubtreeIfNeeded()
        fitGridCards()
        reloadResults()
    }

    /// Cards about 132 points wide, as many columns as fit, filling the row; nothing while the
    /// grid is hidden or narrower than one card.
    private func fitGridCards() {
        guard showsGrid else { return }
        let target = gridScroll.contentSize.width
        let available = target - gridLayout.sectionInset.left - gridLayout.sectionInset.right
        guard available >= 60 else { return }
        let gap = gridLayout.minimumInteritemSpacing
        let columns = max(1, Int((available + gap) / (132 + gap)))
        let width = ((available - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down) - 1  // a row filled exactly wraps
        let size = NSSize(width: width, height: (width * 0.6).rounded() + 22)  // picture, then the name
        // Update frame width and itemSize in an order that keeps itemSize within bounds.width
        // so AppKit's flow layout never sees an item wider than the collection view.
        if grid.frame.width < target {
            grid.setFrameSize(NSSize(width: target, height: grid.frame.height))
            if gridLayout.itemSize != size { gridLayout.itemSize = size }
            gridLayout.invalidateLayout()
        } else if grid.frame.width > target {
            if gridLayout.itemSize != size { gridLayout.itemSize = size }
            grid.setFrameSize(NSSize(width: target, height: grid.frame.height))
            gridLayout.invalidateLayout()
        } else if gridLayout.itemSize != size {
            gridLayout.itemSize = size
            gridLayout.invalidateLayout()
        }
    }

    private func updateModeButton() {
        let name = showsGrid ? "list.bullet" : "square.grid.2x2"
        modeButton.image = NSImage(systemSymbolName: name, accessibilityDescription: showsGrid ? "Show as list" : "Show as grid")
        modeButton.contentTintColor = dimTextColor
    }

    // MARK: Grid

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        let minWidth = gridLayout.itemSize.width + gridLayout.sectionInset.left + gridLayout.sectionInset.right
        guard showsGrid, collectionView.bounds.width >= minWidth else { return 0 }
        return results.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: GridItem.identifier, for: indexPath) as? GridItem ?? GridItem()
        let url = results[indexPath.item]
        item.picture.image = thumbnails[url] ?? NSWorkspace.shared.icon(forFile: url.path)
        item.name.stringValue = url.lastPathComponent
        item.colors = (textColor, accentColor, divider.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) } ?? .separatorColor)
        item.onOpen = { [weak self] in self?.onOpen?(url) }
        if thumbnails[url] == nil { loadThumbnail(url) }
        return item
    }

    /// Dragging a card carries the file itself, as from the list.
    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool { true }
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        results[indexPath.item] as NSURL
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    /// Dragging a row carries the file itself, as dragging from Finder does.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        results[row] as NSURL
    }

    /// Recolour the rows, so the chosen one shows in the accent colour.
    func tableViewSelectionDidChange(_ notification: Notification) {
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<results.count), columnIndexes: [0])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ResultCell.identifier, owner: nil) as? ResultCell ?? ResultCell()
        let url = results[row]
        let selected = tableView.selectedRowIndexes.contains(row)
        let cat = fileCategoryColor(for: url)
        cell.title.stringValue = url.lastPathComponent
        cell.title.textColor = selected ? cat : textColor
        cell.detail.textColor = dimTextColor
        cell.detail.stringValue = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        cell.dot.layer?.backgroundColor = cat.cgColor
        cell.layer?.backgroundColor = (selected ? raisedColor : .clear).cgColor
        cell.icon.image = thumbnails[url] ?? NSWorkspace.shared.icon(forFile: url.path)
        if thumbnails[url] == nil { loadThumbnail(url) }
        return cell
    }

    /// Thumbnails are made here, off the main thread, rather than through Quick Look, so
    /// they leave no thumbnail cache behind on disk.
    private func loadThumbnail(_ url: URL) {
        guard loading.insert(url).inserted else { return }
        Task { [weak self] in
            guard let image = await Self.thumbnail(url) else { return }
            guard let self else { return }
            self.thumbnails[url] = NSImage(cgImage: image, size: .zero)
            if let row = self.results.firstIndex(of: url) {
                self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
                if self.showsGrid { self.grid.reloadItems(at: [IndexPath(item: row, section: 0)]) }
            }
        }
    }

    private nonisolated static func thumbnail(_ url: URL) async -> CGImage? {
        let size = 264  // sharp in the grid's cards on a Retina screen
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: size,
           ] as CFDictionary) {
            return image
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size, height: size)
        return try? await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image  // audio: nil, icon stays
    }

    /// Debug: an image of the panel, for checks that cannot see the screen.
    func savePNG(to url: URL) throws {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// A result in the grid: its thumbnail over its name, no box; the chosen one's name in the
/// accent colour with a thin accent outline round the picture. Double-click previews it.
private final class GridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("gridItem")
    let picture = NSImageView()
    let name = NSTextField(labelWithString: "")
    var onOpen: (() -> Void)?
    var colors: (text: NSColor, accent: NSColor, line: NSColor) = (.labelColor, .controlAccentColor, .separatorColor) { didSet { restyle() } }

    override func loadView() {
        let box = ClickView()
        box.onDoubleClick = { [weak self] in self?.onOpen?() }
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.borderWidth = 1
        name.font = .systemFont(ofSize: 10)
        name.lineBreakMode = .byTruncatingMiddle
        name.alignment = .center
        box.addSubview(picture)
        box.addSubview(name)
        view = box
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = view.bounds
        name.frame = NSRect(x: 0, y: 0, width: b.width, height: 16)
        picture.frame = NSRect(x: 0, y: 18, width: b.width, height: b.height - 18)
    }

    override var isSelected: Bool { didSet { restyle() } }

    private func restyle() {
        name.textColor = isSelected ? colors.accent : colors.text
        picture.layer?.borderColor = (isSelected ? colors.accent : colors.line).cgColor
    }
}

/// Passes clicks on to the grid (selecting, dragging) and reports a double-click.
private final class ClickView: NSView {
    var onDoubleClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?() } else { super.mouseDown(with: event) }
    }
}

private final class ResultCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("result")
    let icon = NSImageView()
    let dot = NSView()
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        title.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingHead
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 10)
        [icon, dot, title, detail].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: 4, width: 38, height: bounds.height - 8)
        dot.frame = NSRect(x: 54, y: bounds.height / 2 + 5, width: 6, height: 6)
        title.frame = NSRect(x: 64, y: bounds.height / 2, width: bounds.width - 72, height: 17)
        detail.frame = NSRect(x: 64, y: bounds.height / 2 - 16, width: bounds.width - 72, height: 14)
    }
}

/// The window's content: the left panel (panes list and search) and the inspector on the
/// right when shown, the canvas between them, the studio toolbar along the top when on, and
/// the status bar along the bottom.
@MainActor
final class ContentView: NSView {
    let canvas: CanvasView
    /// Full-window Patchbay graph lens (Phase 7.1), crossfaded over the center workspace.
    let patchbay: NSView
    /// Full-window Moodboard lens (Phase 8.3), crossfaded over the center workspace.
    let board: NSView
    /// Full-window 3D Stage lens (Phase 9), crossfaded over the center workspace.
    let stage: NSView
    /// Layer 3 — Glass: pinned nodes that float across lens transitions (Phase 7.5).
    let glassOverlay: NSView
    /// The left side panel; shown and hidden as one (Cmd+Shift+F).
    let left: LeftPanel
    var panel: SearchPanel { left.search }
    let inspector: NSView
    /// The Show Deck dock along the bottom of the center workspace (Phase 6.2).
    let deck: NSView
    /// The status bar along the bottom, under everything else.
    let status: NSView
    /// The studio toolbar along the top (KRAMA_SPEC.md Phase 3b step 3).
    let toolbar: NSView
    /// The centered `Cmd+K` command palette floating over the canvas.
    let palette = CommandPalette()
    var showsToolbar = false { didSet { toolbar.isHidden = !showsToolbar; needsLayout = true } }
    var borderlessChrome = false {
        didSet {
            guard borderlessChrome != oldValue else { return }
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }
    private var titlebarInset: CGFloat {
        guard !borderlessChrome, let window else { return 0 }
        return max(0, bounds.height - window.contentLayoutRect.height)
    }
    var showsPatchbay = false {
        didSet {
            guard showsPatchbay != oldValue else { return }
            if showsPatchbay {
                patchbay.layer?.removeAllAnimations()
                patchbay.isHidden = false
                patchbay.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    patchbay.animator().alphaValue = 1
                }
            } else {
                // Hide immediately so NSHostingView never intercepts CanvasView clicks/drags on Workbench return.
                patchbay.layer?.removeAllAnimations()
                patchbay.alphaValue = 0
                patchbay.isHidden = true
            }
            needsLayout = true
        }
    }
    var showsBoard = false {
        didSet {
            guard showsBoard != oldValue else { return }
            if showsBoard {
                board.layer?.removeAllAnimations()
                board.isHidden = false
                board.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    board.animator().alphaValue = 1
                }
            } else {
                board.layer?.removeAllAnimations()
                board.alphaValue = 0
                board.isHidden = true
            }
            needsLayout = true
        }
    }
    var showsStage = false {
        didSet {
            guard showsStage != oldValue else { return }
            if showsStage {
                stage.layer?.removeAllAnimations()
                stage.isHidden = false
                stage.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    stage.animator().alphaValue = 1
                }
            } else {
                stage.layer?.removeAllAnimations()
                stage.alphaValue = 0
                stage.isHidden = true
            }
            needsLayout = true
        }
    }
    var hasPinnedGlass = false {
        didSet {
            glassOverlay.isHidden = !hasPinnedGlass
            needsLayout = true
        }
    }
    static let panelWidth: CGFloat = 300
    static let inspectorWidth: CGFloat = 300
    static let defaultDeckHeight: CGFloat = 250

    init(canvas: CanvasView, patchbay: NSView, board: NSView, stage: NSView, glassOverlay: NSView, left: LeftPanel, inspector: NSView, deck: NSView, status: NSView, toolbar: NSView) {
        self.canvas = canvas; self.patchbay = patchbay; self.board = board; self.stage = stage; self.glassOverlay = glassOverlay
        self.left = left; self.inspector = inspector; self.deck = deck; self.status = status; self.toolbar = toolbar
        super.init(frame: canvas.frame)
        patchbay.isHidden = true
        patchbay.alphaValue = 0
        board.isHidden = true
        board.alphaValue = 0
        stage.isHidden = true
        stage.alphaValue = 0
        glassOverlay.isHidden = true
        left.isHidden = true
        inspector.isHidden = true
        deck.isHidden = true
        toolbar.isHidden = true
        palette.isHidden = true
        for view in [patchbay, board, stage, glassOverlay, inspector, deck, status, toolbar] {
            view.wantsLayer = true
            view.layer?.masksToBounds = true
        }
        addSubview(canvas)
        addSubview(patchbay)
        addSubview(board)
        addSubview(stage)
        addSubview(deck)
        addSubview(left)
        addSubview(inspector)
        addSubview(glassOverlay)
        addSubview(status)
        addSubview(toolbar)
        addSubview(palette)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// The same setting as dragging the line between panes: when on, the edge of the search
    /// panel and of the inspector can be dragged too; off, both keep their normal width.
    var resizable = false {
        didSet { needsLayout = true; window?.invalidateCursorRects(for: self) }
    }
    /// Widths dragged by hand, kept while the setting is off so turning it on restores them.
    private var draggedPanelWidth = ContentView.panelWidth
    private var draggedInspectorWidth = ContentView.inspectorWidth
    private var draggedDeckHeight = ContentView.defaultDeckHeight
    private var panelWidth: CGFloat { resizable ? draggedPanelWidth : Self.panelWidth }
    private var inspectorWidth: CGFloat { resizable ? draggedInspectorWidth : Self.inspectorWidth }
    private var deckHeight: CGFloat { resizable ? draggedDeckHeight : Self.defaultDeckHeight }
    static let minimumSide: CGFloat = 200, minimumCanvas: CGFloat = 240, minimumDeck: CGFloat = 150

    private enum Edge { case panel, inspector, deck }
    private var draggingEdge: Edge?

    /// The panel edge within a few points of a point in this view, when resizing is on.
    private func edge(at point: NSPoint) -> Edge? {
        guard resizable, point.y <= bounds.height - titlebarInset else { return nil }
        if !left.isHidden, abs(point.x - left.frame.maxX) <= 4 { return .panel }
        if !inspector.isHidden, abs(point.x - inspector.frame.minX) <= 4 { return .inspector }
        if !deck.isHidden, point.x >= deck.frame.minX, point.x <= deck.frame.maxX,
           point.y >= deck.frame.maxY - 4, point.y <= deck.frame.maxY + 1 { return .deck }
        return nil
    }

    /// Clicks on an edge come here instead of going to the panel or canvas beneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let superview, edge(at: convert(point, from: superview)) != nil { return self }
        return super.hitTest(point)
    }

    /// Start dragging if `point` is on an edge; true when it was.
    @discardableResult
    func beginEdgeDrag(at point: NSPoint) -> Bool {
        draggingEdge = edge(at: point)
        return draggingEdge != nil
    }

    func continueEdgeDrag(to point: NSPoint) {
        guard let edge = draggingEdge else { return }
        switch edge {
        case .panel:
            let limit = bounds.width - (inspector.isHidden ? 0 : inspectorWidth) - Self.minimumCanvas
            draggedPanelWidth = min(max(point.x, Self.minimumSide), max(Self.minimumSide, limit))
        case .inspector:
            let limit = bounds.width - (left.isHidden ? 0 : panelWidth) - Self.minimumCanvas
            draggedInspectorWidth = min(max(bounds.width - point.x, Self.minimumSide), max(Self.minimumSide, limit))
        case .deck:
            let top = showsToolbar ? StudioToolbar.height : 0
            let maxDeck = max(Self.minimumDeck, bounds.height - titlebarInset - StatusBar.height - top - 160)
            draggedDeckHeight = min(max(point.y - StatusBar.height, Self.minimumDeck), maxDeck)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let edge = edge(at: convert(event.locationInWindow, from: nil)) {
            switch edge {
            case .panel: draggedPanelWidth = Self.panelWidth
            case .inspector: draggedInspectorWidth = Self.inspectorWidth
            case .deck: draggedDeckHeight = Self.defaultDeckHeight
            }
            draggingEdge = nil
            needsLayout = true
            layoutSubtreeIfNeeded()
            window?.invalidateCursorRects(for: self)
            return
        }
        beginEdgeDrag(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseDragged(with event: NSEvent) { continueEdgeDrag(to: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { draggingEdge = nil }

    override func resetCursorRects() {
        guard resizable else { return }
        let usableH = max(0, bounds.height - titlebarInset)
        if !left.isHidden { addCursorRect(NSRect(x: left.frame.maxX - 4, y: 0, width: 8, height: usableH), cursor: .resizeLeftRight) }
        if !inspector.isHidden { addCursorRect(NSRect(x: inspector.frame.minX - 4, y: 0, width: 8, height: usableH), cursor: .resizeLeftRight) }
        if !deck.isHidden { addCursorRect(NSRect(x: deck.frame.minX, y: deck.frame.maxY - 4, width: deck.frame.width, height: 8), cursor: .resizeUpDown) }
    }

    /// Debug: widths of the panels that are open, in points.
    var debugWidths: String {
        "search panel \(left.isHidden ? "closed" : "\(Int(left.frame.width))"), inspector \(inspector.isHidden ? "closed" : "\(Int(inspector.frame.width))"), canvas \(Int(canvas.frame.width))"
    }

    override func layout() {
        super.layout()
        let leftWidth = left.isHidden ? 0 : panelWidth, right = inspector.isHidden ? 0 : inspectorWidth
        let bar = StatusBar.height, top = showsToolbar ? StudioToolbar.height : 0
        let availableTop = max(bar, bounds.height - titlebarInset)
        let height = max(0, availableTop - bar - top)
        let centerW = max(0, bounds.width - leftWidth - right)
        let dHeight = deck.isHidden ? 0 : min(deckHeight, max(120, height - 140))
        status.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bar)
        toolbar.frame = NSRect(x: 0, y: availableTop - top, width: bounds.width, height: top)
        left.frame = NSRect(x: 0, y: bar, width: leftWidth, height: height)
        inspector.frame = NSRect(x: bounds.width - right, y: bar, width: right, height: height)
        deck.frame = NSRect(x: leftWidth, y: bar, width: centerW, height: dHeight)
        canvas.frame = NSRect(x: leftWidth, y: bar + dHeight, width: centerW, height: max(0, height - dHeight))
        patchbay.frame = canvas.frame
        board.frame = canvas.frame
        stage.frame = canvas.frame
        let fitGlass = glassOverlay.fittingSize
        let gw = min(240, max(160, fitGlass.width))
        let gh = min(max(80, fitGlass.height), max(80, canvas.frame.height - 56))
        glassOverlay.frame = NSRect(x: leftWidth + centerW - gw - 10, y: canvas.frame.maxY - gh - 34, width: gw, height: gh)
        canvas.needsLayout = true
        let pw = min(520, max(280, bounds.width - 40))
        let ph = min(320, max(180, height - 48))
        palette.frame = NSRect(x: (bounds.width - pw) / 2, y: max(bar + 16, availableTop - top - ph - 24), width: pw, height: ph)
    }
}
