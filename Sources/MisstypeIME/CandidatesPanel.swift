import Cocoa
import MisstypeMacKit

/// Own candidate window: single source of truth for the highlight.
/// IMKCandidates could display but never moved its highlight programmatically
/// (selectCandidateWithIdentifier: returns YES and does nothing; synthesized
/// events only beep), so selection state lives here and in the controller.
final class CandidatesPanel: NSPanel {
    /// `cells[column][row]`: one column per page. The list layout uses
    /// column 0 only; the grid lays pages side by side.
    private var cells: [[NSButton]] = []
    private var columnWidths: [NSLayoutConstraint] = []
    private var rowHeights: [NSLayoutConstraint] = []
    private let stack = NSStackView()
    private let grid = NSStackView()
    /// Pages shown at once in the grid layout.
    private static let gridColumns = 4
    private var onPick: (Int) -> Void = { _ in }
    private var style = PanelStyle()
    /// 28 pt at the default 15 pt font, scaled with it.
    private var rowHeight: CGFloat { CGFloat((style.fontSize * 28 / 15).rounded()) }
    private let body = NSView(frame: .zero)
    private var lastAnchor: NSRect?
    private let footer = NSTextField(labelWithString: "")
    /// Space between a row's highlight edge and its label, on both sides.
    private static let rowPadding: CGFloat = 8

    init(onPick: @escaping (Int) -> Void) {
        self.onPick = onPick
        super.init(contentRect: NSRect(x: 0, y: 0, width: 240, height: 32),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        animationBehavior = .none

        body.wantsLayer = true
        body.layer?.cornerRadius = CGFloat(style.cornerRadius)
        contentView = body
        applyColors()

        stack.orientation = .vertical
        stack.spacing = 0
        // Leading, full-width rows: a centered stack plus NSButton's centered
        // attributed title pushed long rows to the middle and clipped them
        // on the right once live conversion made every row a sentence.
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: body.topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -3),
        ])
        grid.orientation = .horizontal
        grid.alignment = .top
        grid.spacing = 4
        grid.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(grid)
        grid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        // Create only column 0 initially (list mode); grid columns 1..3 are
        // added lazily only when grid mode is enabled, saving 30 unused
        // NSButtons, ~300 Auto Layout constraints and their CALayers.
        ensureColumns(1)
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        footer.alignment = .right
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(footer)
    }

    /// Lazily constructs grid columns up to `count` (1..gridColumns).
    private func ensureColumns(_ count: Int) {
        let target = min(max(count, 1), Self.gridColumns)
        while cells.count < target {
            let column = NSStackView()
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 0
            column.translatesAutoresizingMaskIntoConstraints = false
            let width = column.widthAnchor.constraint(equalToConstant: 100)
            width.priority = .defaultHigh // the panel's capped width wins; rows truncate
            width.isActive = true
            columnWidths.append(width)
            var rows: [NSButton] = []
            for _ in 0..<SelectionKeys.pageSizes.upperBound {
                let row = NSButton(title: "", target: self, action: #selector(rowClicked(_:)))
                row.bezelStyle = .inline
                row.bezelColor = .clear
                row.isBordered = false
                row.font = .systemFont(ofSize: style.fontSize)
                row.alignment = .left
                row.contentTintColor = .labelColor
                row.translatesAutoresizingMaskIntoConstraints = false
                let height = row.heightAnchor.constraint(equalToConstant: rowHeight)
                height.isActive = true
                rowHeights.append(height)
                (row.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingHead
                column.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
                rows.append(row)
            }
            cells.append(rows)
            grid.addArrangedSubview(column)
        }
    }

    /// Each visible row's tag is its index in the full list.
    @objc private func rowClicked(_ sender: NSButton) {
        onPick(sender.tag)
    }

    /// Dynamic colors resolve to fixed CGColors when assigned to a layer, so
    /// they are re-resolved under the panel's appearance on every update.
    private func applyColors() {
        palette = style.theme.palette(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            body.layer?.backgroundColor = (palette?.background ?? NSColor.windowBackgroundColor).cgColor
        }
    }

    /// Theme colors for the current appearance; nil = system colors.
    private var palette: PanelTheme.Palette?

    private func applyStyle(_ next: PanelStyle) {
        guard next != style else { return }
        style = next
        switch next.appearance {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        for height in rowHeights { height.constant = rowHeight }
        body.layer?.cornerRadius = CGFloat(next.cornerRadius)
    }

    private var highlightColor: CGColor {
        var color = CGColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // Neutral gray, never the accent: selectedContentBackgroundColor
            // follows the system accent (pink on one test machine) and looks loud.
            color = (palette?.highlight ?? NSColor.unemphasizedSelectedContentBackgroundColor).cgColor
        }
        return color
    }

    static func hint(for mark: SessionView.Mark) -> String {
        switch mark.action {
        case .add: return L("⏎ add “%@”  %@", mark.text, mark.reading)
        case .remove: return L("⏎ remove “%@”  %@", mark.text, mark.reading)
        case .tooShort: return L("Mark %d–%d syllables", 2, 8)
        case .tooLong: return L("Mark %d–%d syllables", 2, 8)
        case .unavailable: return L("Can't add this selection")
        }
    }

    @objc override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    /// Row label: the selection key for that slot. Bright only in selection
    /// mode, where the key picks; dim while typing, where it is a Zhuyin key.
    /// Grid columns other than the current page get no key: the selection
    /// keys address only the page holding the highlight.
    private func rowTitle(index: Int, text: String, labeled: Bool) -> NSAttributedString {
        let key = labeled && keyLabels.indices.contains(index) ? keyLabels[index] : " "
        let digit = NSMutableAttributedString(
            string: "\(key)  ",
            attributes: [.font: style.keyFont,
                         .foregroundColor: keysActive ? palette?.key ?? NSColor.secondaryLabelColor
                                                      : palette?.dimKey ?? NSColor.quaternaryLabelColor])
        let body = NSAttributedString(
            string: text,
            attributes: [.font: style.wordFont,
                         .foregroundColor: palette?.text ?? NSColor.labelColor])
        digit.append(body)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        // The button cell draws flush left; the indent keeps the key label off
        // the highlight's edge (measured back in `update`).
        paragraph.firstLineHeadIndent = Self.rowPadding
        paragraph.headIndent = Self.rowPadding
        paragraph.lineBreakMode = .byTruncatingHead
        digit.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: digit.length))
        return digit
    }

    /// Rebuild rows, move highlight, follow the caret. No-op animations.
    /// Anchor chain: fresh caret rect > last good rect > mouse position.
    /// Paging is a window over the list: `pageSize` rows show the page holding
    /// `selected` (Down / Up walk the full list; Tab / Shift+Tab, PageUp /
    /// PageDown, or - / = in selection mode, flip whole pages; plain
    /// Left/Right move the syllable cursor and never page). The grid layout
    /// shows up to `gridColumns` pages side by side.
    /// The composition itself is the client's marked text (and caret): the
    /// panel draws only the rows, never a copy of the preedit.
    /// Frame stability (the anti-jitter contract): x sticky for the whole
    /// visible session, y bottom-anchored to the caret line. Width fits the
    /// widest row (capped) and eases via
    /// placeFrame instead of snapping — the panel breathes smoothly, never
    /// jumps or chases the caret horizontally mid-composition. Content
    /// itself always swaps instantly.
    private(set) var page = 0
    private var pageSize = SelectionKeys.defaultPageSize
    /// Max panel width: content fits below this; longer rows truncate
    /// (front) instead of stretching across the screen.
    private let panelWidth: CGFloat = 300
    /// Session x anchor: set when the panel opens, cleared on hide.
    private var sessionX: CGFloat?

    private var keyLabels: [String] = []
    private var keysActive = false

    func update(candidates: [String], selected: Int,
                keyLabels: [String] = [], keysActive: Bool = false,
                pageSize: Int = SelectionKeys.defaultPageSize,
                style: PanelStyle = PanelStyle(),
                anchor: NSRect?,
                mark: SessionView.Mark? = nil) {
        self.keyLabels = keyLabels
        self.keysActive = keysActive
        applyStyle(style)
        applyColors() // also follows a system light/dark switch
        let size = min(max(pageSize, 1), SelectionKeys.pageSizes.upperBound)
        self.pageSize = size
        let total = candidates
        let pages = max((total.count + size - 1) / size, 1)
        page = min(max(selected, 0) / size, pages - 1)
        // Grid: the window of `gridColumns` pages holding the current one.
        // Up/Down walk the whole list across columns and Tab turns pages;
        // Left/Right stay the syllable cursor, so no key moves sideways.
        let columnCount = style.grid ? min(pages, Self.gridColumns) : 1
        ensureColumns(columnCount)
        let firstPage = style.grid ? page / Self.gridColumns * Self.gridColumns : page
        var fitted: [CGFloat] = []
        var tallest = 0
        for column in 0..<cells.count {
            let pageIndex = firstPage + column
            let shown = column < columnCount && pageIndex < pages
                ? Array(total.dropFirst(pageIndex * size).prefix(size)) : []
            // Rows show where the candidates differ (CandidateDisplay), not
            // eight front-truncated copies of the same long sentence.
            let display = CandidateDisplay.windows(shown)
            var widest: CGFloat = 0
            for (index, row) in cells[column].enumerated() {
                guard index < shown.count else {
                    row.isHidden = true
                    continue
                }
                let global = pageIndex * size + index
                row.tag = global
                row.title = ""
                row.attributedTitle = rowTitle(index: index, text: display[index], labeled: pageIndex == page)
                row.isHidden = false
                row.wantsLayer = true
                row.layer?.cornerRadius = style.rowCornerRadius
                row.layer?.backgroundColor = global == selected ? highlightColor : CGColor.clear
                // Measured from the strings, not fittingSize: rows are pinned
                // to the column width, so their fitting size ignores content.
                widest = max(widest, ceil(row.attributedTitle.size().width) + 12 + 2 * Self.rowPadding)
            }
            grid.arrangedSubviews[column].isHidden = shown.isEmpty
            columnWidths[column].constant = widest
            if !shown.isEmpty { fitted.append(widest) }
            tallest = max(tallest, shown.count)
        }
        footer.stringValue = pages > 1 ? "\(page + 1) / \(pages)" : ""
        footer.textColor = palette?.dimKey ?? NSColor.tertiaryLabelColor
        if let mark {
            // Phrase marking: the footer says what Return will do.
            footer.stringValue = Self.hint(for: mark)
            footer.textColor = mark.action == .add || mark.action == .remove
                ? palette?.key ?? NSColor.secondaryLabelColor : NSColor.systemOrange
        }
        let height = CGFloat(tallest) * rowHeight + 6 + 16
        // Fitted width: the widest row per column, capped and eased by
        // placeFrame, so the panel hugs content without snapping.
        let maxWidth = panelWidth * CGFloat(columnCount)
        let fittedWidth = fitted.reduce(0, +) + CGFloat(max(fitted.count - 1, 0)) * grid.spacing + 8
        if let anchor = anchor { lastAnchor = anchor }
        let target = anchor ?? lastAnchor
        if let anchor = target,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) })
            ?? NSScreen.main {
            let visible = screen.visibleFrame
            let width = min(fittedWidth, maxWidth, visible.width)
            // Fixed direction: always above the caret (never covers the text
            // being typed); flip below only when clipped at the top. X is
            // sticky per visible session — typing advances the caret but the
            // panel stays put; only the height breathes, bottom-anchored.
            let originX: CGFloat
            if let sticky = sessionX {
                originX = min(max(sticky, visible.minX), visible.maxX - width)
            } else {
                originX = min(max(anchor.minX, visible.minX), visible.maxX - width)
                sessionX = originX
            }
            var origin = NSPoint(x: originX, y: anchor.maxY + 6)
            if origin.y + height > visible.maxY { origin.y = anchor.minY - height - 6 }
            placeFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)))
        } else {
            // No caret info at all (client without firstRect): park near the
            // mouse instead of the 0,0 corner; typing rarely moves the mouse.
            let mouse = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main {
                let visible = screen.visibleFrame
                let width = min(maxWidth, visible.width)
                let originX: CGFloat
                if let sticky = sessionX {
                    originX = min(max(sticky, visible.minX), visible.maxX - width)
                } else {
                    originX = min(max(mouse.x, visible.minX), visible.maxX - width)
                    sessionX = originX
                }
                var origin = NSPoint(x: originX, y: mouse.y + 12)
                if origin.y + height > visible.maxY { origin.y = mouse.y - height - 12 }
                placeFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)))
            } else {
                setContentSize(NSSize(width: maxWidth, height: height))
            }
        }
        orderFront(nil)
    }

    /// Frame placement: instant on first show (no fade-in weirdness), eased
    /// afterwards so resizes read as motion, not jumps. Content (rows,
    /// header, highlight) is always swapped synchronously before this runs.
    private func placeFrame(_ rect: NSRect) {
        guard isVisible else {
            setFrame(rect, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(rect, display: true)
        }
    }

    func hidePanel() {
        sessionX = nil
        orderOut(nil)
    }
}
