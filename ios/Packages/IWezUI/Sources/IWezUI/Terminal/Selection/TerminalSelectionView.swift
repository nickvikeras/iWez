#if canImport(UIKit)
import IWezRender
import UIKit

/// Native selection over the terminal content (DESIGN §10.5, §7.3 long-press "M2: native
/// handles"): a read-only `UITextInput` whose document is the pane's cached rows
/// (``TerminalTextGrid``), drawn by `UITextSelectionDisplayInteraction` (highlight and handles)
/// with the system loupe while a handle or a long-press moves, and an `UIEditMenuInteraction` menu
/// with Copy, Select Visible and "Copy visible / last N lines…" (the M1 copy sheet).
///
/// The view overlays the renderer's surface and takes no touches: ``TerminalPaneUIView``'s own
/// recognizers drive it, so the §7.3 content gestures keep their rules. It never becomes first
/// responder, so selecting leaves the key-input view focused: the soft keyboard stays up and input
/// stays armed (§6.6).
@MainActor
final class TerminalSelectionView: UIView {
    /// "Copy visible / last N lines…": the M1 copy sheet (§7.3).
    var onOpenCopySheet: @MainActor () -> Void = {}
    /// The stable row at the top of the view and how many rows it shows ("Select Visible").
    var rowsOnScreen: @MainActor () -> (top: Int64, count: Int) = { (0, 0) }
    var writePasteboard: @MainActor (String) -> Void = { UIPasteboard.general.string = $0 }

    private(set) var grid = TerminalTextGrid(store: PaneRowStore())
    private(set) var geometry = TerminalSelectionGeometry(
        origin: .zero, cellWidth: 1, cellHeight: 1, displayTop: 0, viewSize: .zero)
    private(set) var selection: TerminalSelection?

    private var display: UITextSelectionDisplayInteraction!
    private var editMenu: UIEditMenuInteraction!
    private var loupe: UITextLoupeSession?
    private lazy var stringTokenizer = UITextInputStringTokenizer(textInput: self)
    /// The word a long-press started on; the drag extends the selection by words from it.
    private var pressedWord: TerminalTextRange?
    /// The fixed end while a handle moves, and the handle's offset from the finger.
    private var handleDrag: (anchor: TerminalTextPosition, offset: CGPoint)?

    weak var inputDelegate: UITextInputDelegate?
    var markedTextStyle: [NSAttributedString.Key: Any]?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        // The pane view is the VoiceOver element (§12.2); this view never is one.
        accessibilityElementsHidden = true
        let display = UITextSelectionDisplayInteraction(textInput: self, delegate: self)
        addInteraction(display)
        self.display = display
        let editMenu = UIEditMenuInteraction(delegate: self)
        addInteraction(editMenu)
        self.editMenu = editMenu
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var canBecomeFirstResponder: Bool { false }

    // MARK: Feeding

    /// The pane's rows changed: the selection stays on its stable rows, or ends when they are gone.
    func update(store: PaneRowStore) {
        grid = TerminalTextGrid(store: store)
        guard let selection else { return }
        if let followed = selection.following(store) {
            self.selection = followed
            display.setNeedsSelectionUpdate()
        } else {
            clearSelection()
        }
    }

    /// The rows moved on screen (scroll, pan, zoom, new output).
    func update(geometry: TerminalSelectionGeometry) {
        guard geometry != self.geometry else { return }
        self.geometry = geometry
        guard selection != nil else { return }
        display.setNeedsSelectionUpdate()
        editMenu.updateVisibleMenuPosition(animated: false)
    }

    // MARK: Selection

    var hasSelection: Bool { selection != nil }

    /// The selected text, per the copy rules (``TerminalTextGrid/text(in:)``).
    var selectedText: String? {
        selection.map { grid.text(in: $0.range) }
    }

    func clearSelection() {
        endLoupe()
        pressedWord = nil
        handleDrag = nil
        editMenu.dismissMenu()
        setSelection(nil)
    }

    /// Puts the selected text on the pasteboard; false without a selection.
    @discardableResult
    func copySelection() -> Bool {
        guard let text = selectedText, !text.isEmpty else { return false }
        writePasteboard(text)
        return true
    }

    /// Selects the rows on screen and offers the menu for them.
    func selectVisible() {
        let shown = rowsOnScreen()
        guard let range = grid.wholeRows(top: shown.top, count: shown.count) else { return }
        setSelection(range)
        // After the menu that asked for it has gone.
        Task { @MainActor [weak self] in self?.presentMenu(at: nil) }
    }

    /// Whether `point` lies on the selection's highlight.
    func selectionContains(_ point: CGPoint) -> Bool {
        guard let selection else { return false }
        return geometry.selectionRects(for: selection.range, in: grid.store).contains { $0.rect.contains(point) }
    }

    private func setSelection(_ range: TerminalTextRange?) {
        let next = range.flatMap { $0.isEmpty ? nil : TerminalSelection(range: $0, store: grid.store) }
        guard next != selection else { return }
        inputDelegate?.selectionWillChange(self)
        selection = next
        inputDelegate?.selectionDidChange(self)
        display.isActivated = next != nil
        display.setNeedsSelectionUpdate()
    }

    // MARK: Long-press (§7.3)

    /// A long-press began at `point`: selects the word under it. Returns false when there is no
    /// text there (an empty row), leaving any selection as it was.
    @discardableResult
    func beginPress(at point: CGPoint) -> Bool {
        editMenu.dismissMenu()
        let cell = geometry.cell(at: point, in: grid.store)
        guard let word = grid.word(row: cell.row, column: cell.column) else { return false }
        pressedWord = word
        setSelection(word)
        beginLoupe(at: point)
        return true
    }

    /// The pressing finger moved: the selection runs from the first word to the one under it.
    func movePress(to point: CGPoint) {
        guard let pressedWord else { return }
        let cell = geometry.cell(at: point, in: grid.store)
        let reached = grid.word(row: cell.row, column: cell.column)
            ?? { let position = geometry.position(at: point, in: grid); return TerminalTextRange(position, position) }()
        setSelection(pressedWord.union(reached))
        moveLoupe(to: point, caret: reached.start < pressedWord.start ? reached.start : reached.end)
    }

    /// The long-press ended: offers the menu at the selection, or at `point` without one.
    func endPress(at point: CGPoint) {
        endLoupe()
        let hadWord = pressedWord != nil
        pressedWord = nil
        presentMenu(at: hadWord ? nil : point)
    }

    func cancelPress() {
        endLoupe()
        pressedWord = nil
    }

    // MARK: Handles

    /// The handle whose touch area holds `point`.
    func handle(at point: CGPoint) -> TerminalSelectionGeometry.Handle? {
        selection.flatMap { geometry.handle(near: point, range: $0.range, in: grid.store) }
    }

    func beginHandleDrag(_ handle: TerminalSelectionGeometry.Handle, at point: CGPoint) {
        guard let range = selection?.range else { return }
        editMenu.dismissMenu()
        let moving = handle == .start ? range.start : range.end
        let caret = geometry.caretRect(for: moving, in: grid.store)
        handleDrag = (
            anchor: handle == .start ? range.end : range.start,
            offset: CGPoint(x: caret.minX - point.x, y: caret.midY - point.y))
        beginLoupe(at: CGPoint(x: caret.minX, y: caret.midY))
    }

    func moveHandleDrag(to point: CGPoint) {
        guard let handleDrag else { return }
        let target = CGPoint(x: point.x + handleDrag.offset.x, y: point.y + handleDrag.offset.y)
        let position = geometry.position(at: target, in: grid)
        guard position != handleDrag.anchor else { return }
        setSelection(TerminalTextRange(handleDrag.anchor, position))
        moveLoupe(to: target, caret: position)
    }

    func endHandleDrag() {
        guard handleDrag != nil else { return }
        handleDrag = nil
        endLoupe()
        presentMenu(at: nil)
    }

    // MARK: Loupe

    private func beginLoupe(at point: CGPoint) {
        loupe?.invalidate()
        loupe = UITextLoupeSession.begin(at: point, fromSelectionWidgetView: nil, in: self)
    }

    private func moveLoupe(to point: CGPoint, caret position: TerminalTextPosition) {
        loupe?.move(to: point, withCaretRect: caretRect(at: position), trackingCaret: true)
    }

    private func endLoupe() {
        loupe?.invalidate()
        loupe = nil
    }

    // MARK: Menu

    /// Shows the edit menu over the selection, or at `point` (view coordinates).
    func presentMenu(at point: CGPoint?) {
        let source = point ?? selectionBounds.map { CGPoint(x: $0.midX, y: $0.minY) }
        guard let source else { return }
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: source))
    }

    /// The shown part of the selection's highlight, nil when none of it is on screen.
    private var selectionBounds: CGRect? {
        guard let selection else { return nil }
        let rects = geometry.selectionRects(for: selection.range, in: grid.store).map(\.rect)
        guard let first = rects.first else { return nil }
        let union = rects.dropFirst().reduce(first) { $0.union($1) }.intersection(bounds)
        return union.isNull || union.isEmpty ? nil : union
    }

    fileprivate func menu() -> UIMenu {
        var items: [UIMenuElement] = []
        if selection != nil {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.copySelection()
            })
        }
        items.append(UIAction(title: "Select Visible", image: UIImage(systemName: "text.viewfinder")) { [weak self] _ in
            self?.selectVisible()
        })
        items.append(UIAction(title: "Copy visible / last N lines…", image: UIImage(systemName: "doc.on.clipboard")) {
            [weak self] _ in self?.onOpenCopySheet()
        })
        return UIMenu(children: items)
    }

    fileprivate func menuTarget(_ configuration: UIEditMenuConfiguration) -> CGRect {
        selectionBounds ?? CGRect(origin: configuration.sourcePoint, size: .zero)
    }

    // MARK: Geometry for UITextInput

    fileprivate func caretRect(at position: TerminalTextPosition) -> CGRect {
        geometry.caretRect(for: position, in: grid.store).insetBy(dx: -1, dy: 0)
    }
}

extension TerminalSelectionView: UITextSelectionDisplayInteractionDelegate {}

extension TerminalSelectionView: @MainActor UIEditMenuInteractionDelegate {
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        // Only the terminal's own items: the suggested ones belong to the key-input view (paste
        // into the pane), which this menu is not about.
        menu()
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration
    ) -> CGRect {
        menuTarget(configuration)
    }
}

// MARK: - UITextInput (read-only)

/// A ``TerminalTextPosition`` as UIKit passes it around.
final class TerminalTextPositionObject: UITextPosition {
    let position: TerminalTextPosition

    init(_ position: TerminalTextPosition) {
        self.position = position
        super.init()
    }
}

/// A ``TerminalTextRange`` as UIKit passes it around.
final class TerminalTextRangeObject: UITextRange {
    let range: TerminalTextRange

    init(_ range: TerminalTextRange) {
        self.range = range
        super.init()
    }

    override var start: UITextPosition { TerminalTextPositionObject(range.start) }
    override var end: UITextPosition { TerminalTextPositionObject(range.end) }
    override var isEmpty: Bool { range.isEmpty }
}

/// One row's part of the highlight.
private final class TerminalTextSelectionRect: UITextSelectionRect {
    private let value: TerminalSelectionGeometry.SelectionRect

    init(_ value: TerminalSelectionGeometry.SelectionRect) {
        self.value = value
        super.init()
    }

    override var rect: CGRect { value.rect }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var containsStart: Bool { value.containsStart }
    override var containsEnd: Bool { value.containsEnd }
    override var isVertical: Bool { false }
}

extension TerminalSelectionView: UITextInput {
    private func position(_ object: UITextPosition) -> TerminalTextPosition {
        (object as? TerminalTextPositionObject)?.position ?? grid.startOfDocument
    }

    private func range(_ object: UITextRange) -> TerminalTextRange {
        (object as? TerminalTextRangeObject)?.range ?? TerminalTextRange(position(object.start), position(object.end))
    }

    // Text

    func text(in range: UITextRange) -> String? { grid.text(in: self.range(range)) }

    func replace(_ range: UITextRange, withText text: String) {}

    var hasText: Bool { !grid.rows.isEmpty }

    func insertText(_ text: String) {}

    func deleteBackward() {}

    // Selection and marked text

    var selectedTextRange: UITextRange? {
        get { selection.map { TerminalTextRangeObject($0.range) } }
        set { setSelection(newValue.map { grid.clampedRange(range($0)) }) }
    }

    var markedTextRange: UITextRange? { nil }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}

    func unmarkText() {}

    // Positions

    var beginningOfDocument: UITextPosition { TerminalTextPositionObject(grid.startOfDocument) }

    var endOfDocument: UITextPosition { TerminalTextPositionObject(grid.endOfDocument) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        TerminalTextRangeObject(TerminalTextRange(position(fromPosition), position(toPosition)))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        grid.position(self.position(position), offsetBy: offset).map(TerminalTextPositionObject.init)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        let start = self.position(position)
        switch direction {
        case .left: return self.position(from: position, offset: -offset)
        case .right: return self.position(from: position, offset: offset)
        case .up, .down:
            let row = start.row + Int64(direction == .up ? -offset : offset)
            guard grid.rows.contains(row) else { return nil }
            return TerminalTextPositionObject(grid.clamped(TerminalTextPosition(row: row, column: start.column)))
        @unknown default: return nil
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = self.position(position)
        let b = self.position(other)
        return a < b ? .orderedAscending : a == b ? .orderedSame : .orderedDescending
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        grid.offset(from: position(from), to: position(toPosition))
    }

    var tokenizer: UITextInputTokenizer { stringTokenizer }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        let range = self.range(range)
        return TerminalTextPositionObject(direction == .left || direction == .up ? range.start : range.end)
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let other = self.position(from: position, in: direction, offset: 1) else { return nil }
        return textRange(from: position, to: other)
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // Geometry

    func firstRect(for range: UITextRange) -> CGRect {
        geometry.selectionRects(for: self.range(range), in: grid.store).first?.rect ?? .null
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        caretRect(at: self.position(position))
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        geometry.selectionRects(for: self.range(range), in: grid.store).map(TerminalTextSelectionRect.init)
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        TerminalTextPositionObject(geometry.position(at: point, in: grid))
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        let range = self.range(range)
        return TerminalTextPositionObject(min(max(geometry.position(at: point, in: grid), range.start), range.end))
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        let cell = geometry.cell(at: point, in: grid.store)
        guard grid.rows.contains(cell.row) else { return nil }
        let layout = grid.layout(of: cell.row)
        guard let index = layout.cellIndex(covering: cell.column) else { return nil }
        let hit = layout.cells[index]
        return TerminalTextRangeObject(TerminalTextRange(
            TerminalTextPosition(row: cell.row, column: hit.column),
            TerminalTextPosition(row: cell.row, column: hit.endColumn)))
    }
}
#endif
