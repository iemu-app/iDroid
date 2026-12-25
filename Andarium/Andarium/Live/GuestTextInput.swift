// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

private final class GuestTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
}

private final class GuestTextRange: UITextRange {
    let range: Range<Int>
    init(_ range: Range<Int>) { self.range = range }
    override var start: UITextPosition { GuestTextPosition(range.lowerBound) }
    override var end: UITextPosition { GuestTextPosition(range.upperBound) }
    override var isEmpty: Bool { range.isEmpty }
}

/// The device keyboard's view of the editor an Android application focused,
/// over the guest's screen. It takes no touch (the screen under it does) and
/// draws nothing; as the first responder it brings up the device's keyboard,
/// and the device's input methods (composition, autocorrection, dictation, a
/// Mac's input sources) edit `GuestTextMirror`, whose edits `send` passes to
/// the guest's keyboard service. Arrow, Tab, Escape, Insert, forward-delete,
/// Home, End, Page and function keys and Command shortcuts go to Android as
/// key presses, so Android's own editor moves, selects, copies and pastes; so
/// do the device keyboard's own moves of the selection (its arrow keys, its
/// space bar's trackpad). For an editor that takes keys, not text, the other
/// keys of a hardware keyboard pass to the display
/// (`GuestMetalView.takesPassingKeys`).
final class GuestTextInputView: UIView, UITextInput {
    var send: ((GuestKeyboardEdit, Int) -> Void)?
    /// The view stopped being the first responder while an editor was open,
    /// as the keyboard's dismiss key or another view that takes the keyboard
    /// makes it: the person put the keyboard away.
    var dismissed: (() -> Void)?
    /// The insertion point, in this view's points.
    var caret: CGRect = .zero
    private(set) var mirror = GuestTextMirror()

    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var markedTextStyle: [NSAttributedString.Key: Any]?

    var keyboardType: UIKeyboardType = .default
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .default
    var spellCheckingType: UITextSpellCheckingType = .default
    var returnKeyType: UIReturnKeyType = .default
    var isSecureTextEntry = false
    var textContentType: UITextContentType! = nil
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    override var canBecomeFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let editing = mirror.editor != nil
        let resigned = super.resignFirstResponder()
        if resigned, editing { dismissed?() }
        return resigned
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    // MARK: The guest's editor

    /// A newly focused editor: its traits and its text.
    func start(_ editor: GuestKeyboardEditor, _ context: GuestKeyboardContext) {
        apply(GuestKeyboardTraits(editor))
        changeMirror { $0.start(editor, context) }
        if isFirstResponder { reloadInputViews() }
    }

    func report(_ context: GuestKeyboardContext) {
        var changed = mirror
        guard changed.report(context) else { return }
        changeMirror { $0 = changed }
    }

    func end() {
        changeMirror { $0.end() }
    }

    private func changeMirror(_ change: (inout GuestTextMirror) -> Void) {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        change(&mirror)
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    private func apply(_ traits: GuestKeyboardTraits) {
        keyboardType = switch traits.layout {
        case .text: .default
        case .url: .URL
        case .email: .emailAddress
        case .numbers: .numbersAndPunctuation
        }
        autocapitalizationType = switch traits.capitalization {
        case .none: .none
        case .words: .words
        case .sentences: .sentences
        case .all: .allCharacters
        }
        autocorrectionType = traits.autocorrection.map { $0 ? .yes : .no } ?? .default
        spellCheckingType = traits.autocorrection == false ? .no : .default
        isSecureTextEntry = traits.secure
        returnKeyType = switch traits.returnKey {
        case .standard: .default
        case .go: .go
        case .search: .search
        case .send: .send
        case .next: .next
        case .done: .done
        }
        textContentType = switch traits.content {
        case .none: nil
        case .url: .URL
        case .email: .emailAddress
        case .password: .password
        case .name: .name
        case .address: .fullStreetAddress
        case .phone: .telephoneNumber
        }
    }

    private func edit(_ edit: (inout GuestTextMirror) -> (GuestKeyboardEdit, Int)) {
        let (message, sequence) = edit(&mirror)
        send?(message, sequence)
    }

    // MARK: UIKeyInput

    var hasText: Bool { !mirror.units.isEmpty }

    func insertText(_ text: String) {
        edit { $0.insert(text) }
    }

    func deleteBackward() {
        edit { $0.deleteBackward() }
    }

    // MARK: UITextInput

    private func offset(_ position: UITextPosition) -> Int {
        (position as? GuestTextPosition)?.offset ?? 0
    }

    private func bounds(_ range: UITextRange) -> Range<Int> {
        let start = offset(range.start), end = offset(range.end)
        let low = max(0, min(start, end)), high = min(mirror.units.count, max(start, end))
        return low..<max(low, high)
    }

    func text(in range: UITextRange) -> String? {
        mirror.text(in: bounds(range))
    }

    func replace(_ range: UITextRange, withText text: String) {
        let target = bounds(range)
        if target == (mirror.marked ?? mirror.selection) {
            insertText(text)
        } else {
            edit { $0.replace(target, with: text) }
        }
    }

    /// Android owns the caret: a move the device's keyboard makes goes to
    /// Android's editor as arrow presses, and Android's report of the
    /// selection comes back. A range it selects stays the mirror's until the
    /// next edit (`GuestTextMirror.select`).
    var selectedTextRange: UITextRange? {
        get { GuestTextRange(mirror.selection) }
        set {
            guard let newValue else { return }
            for (message, sequence) in mirror.select(bounds(newValue)) { send?(message, sequence) }
        }
    }

    var markedTextRange: UITextRange? {
        mirror.marked.map { GuestTextRange($0) }
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let text = markedText ?? ""
        let selected = selectedRange.location == NSNotFound
            ? text.utf16.count..<text.utf16.count
            : selectedRange.location..<(selectedRange.location + selectedRange.length)
        // A range the keyboard selected goes first; the composition takes its place.
        if let (message, sequence) = mirror.settle() { send?(message, sequence) }
        edit { $0.setMarked(text, selected: selected) }
    }

    func unmarkText() {
        guard let (message, sequence) = mirror.unmark() else { return }
        send?(message, sequence)
    }

    var beginningOfDocument: UITextPosition { GuestTextPosition(0) }
    var endOfDocument: UITextPosition { GuestTextPosition(mirror.units.count) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        let start = offset(fromPosition), end = offset(toPosition)
        return GuestTextRange(min(start, end)..<max(start, end))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        let target = self.offset(position) + offset
        guard (0...mirror.units.count).contains(target) else { return nil }
        return GuestTextPosition(target)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up: self.position(from: position, offset: -offset)
        default: self.position(from: position, offset: offset)
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = offset(position), b = offset(other)
        return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        offset(toPosition) - offset(from)
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: range.start
        default: range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        let at = offset(position)
        switch direction {
        case .left, .up: return GuestTextRange(max(0, at - 1)..<at)
        default: return GuestTextRange(at..<min(mirror.units.count, at + 1))
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // MARK: The space bar's trackpad

    /// Where the floating cursor started, how many arrow presses its moves
    /// have sent each way since, and how far across the text lets it go.
    private var floating: (origin: CGPoint, columns: Int, rows: Int, range: ClosedRange<Int>)?

    func beginFloatingCursor(at point: CGPoint) {
        let around = mirror.charactersAround
        floating = (point, 0, 0, -around.before...around.after)
    }

    /// The mirror has no layout to place the floating cursor in, so its moves
    /// go to Android as arrow presses: one a character, about four fifths of
    /// the caret's height, across, within the text, and in an editor of more
    /// than one line one a line, the caret's height, up or down. An arrow
    /// past the text would move Android's focus out of the editor.
    func updateFloatingCursor(at point: CGPoint) {
        guard var moved = floating else { return }
        let column = min(max(caret.height * 0.8, 6), 24)
        let row = min(max(caret.height, 12), 40)
        let across = Int(((point.x - moved.origin.x) / column).rounded(.towardZero))
        let columns = min(max(across, moved.range.lowerBound), moved.range.upperBound)
        let rows = mirror.multiLine ? Int(((point.y - moved.origin.y) / row).rounded(.towardZero)) : 0
        for _ in 0..<abs(columns - moved.columns) {
            edit { $0.key(code: columns < moved.columns ? 21 : 22, meta: 0) }
        }
        for _ in 0..<abs(rows - moved.rows) {
            edit { $0.key(code: rows < moved.rows ? 19 : 20, meta: 0) }
        }
        moved.columns = columns
        moved.rows = rows
        floating = moved
    }

    func endFloatingCursor() {
        floating = nil
    }

    func firstRect(for range: UITextRange) -> CGRect { caret }
    func caretRect(for position: UITextPosition) -> CGRect { caret }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { GuestTextPosition(mirror.selection.lowerBound) }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.start }
    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    // MARK: Keys

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = sendKeys(presses)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { !isAndroidKey($0) }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { !isAndroidKey($0) }
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    private func isAndroidKey(_ press: UIPress) -> Bool {
        guard let key = press.key else { return false }
        return Self.androidKey(key) != nil
    }

    /// Sends the presses that are Android keys and answers the others.
    private func sendKeys(_ presses: Set<UIPress>) -> Set<UIPress> {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let (code, meta) = Self.androidKey(key) else {
                rest.insert(press)
                continue
            }
            edit { $0.key(code: code, meta: meta) }
        }
        return rest
    }

    private static let shift = 0x41, alt = 0x12, control = 0x3000

    /// The Android key code and meta state for a key the device's input
    /// methods do not type: Command acts as Android's Control, and Command or
    /// Option with an arrow moves by line, document or word as on a Mac.
    private static func androidKey(_ key: UIKey) -> (Int, Int)? {
        let flags = key.modifierFlags
        var meta = flags.contains(.shift) ? shift : 0
        if flags.contains(.alternate) { meta |= alt }
        if flags.contains(.control) { meta |= control }
        let command = flags.contains(.command)
        switch key.keyCode {
        case .keyboardLeftArrow:
            if command { return (122, meta) }
            return (21, flags.contains(.alternate) ? (meta & ~alt) | control : meta)
        case .keyboardRightArrow:
            if command { return (123, meta) }
            return (22, flags.contains(.alternate) ? (meta & ~alt) | control : meta)
        case .keyboardUpArrow: return command ? (122, meta | control) : (19, meta)
        case .keyboardDownArrow: return command ? (123, meta | control) : (20, meta)
        case .keyboardTab: return (61, meta)
        case .keyboardEscape: return (111, meta)
        case .keyboardDeleteForward: return (112, meta)
        case .keyboardHome: return (122, meta)
        case .keyboardEnd: return (123, meta)
        case .keyboardPageUp: return (92, meta)
        case .keyboardPageDown: return (93, meta)
        case .keyboardInsert: return (124, meta)
        case .keyboardF1, .keyboardF2, .keyboardF3, .keyboardF4, .keyboardF5, .keyboardF6, .keyboardF7, .keyboardF8,
             .keyboardF9, .keyboardF10, .keyboardF11, .keyboardF12:
            return (131 + key.keyCode.rawValue - UIKeyboardHIDUsage.keyboardF1.rawValue, meta)
        default:
            break
        }
        guard command || flags.contains(.control) else { return nil }
        let letters = key.charactersIgnoringModifiers.lowercased().unicodeScalars
        guard letters.count == 1, let letter = letters.first, ("a"..."z").contains(letter) else { return nil }
        return (29 + Int(letter.value - UnicodeScalar("a").value), meta | control)
    }
}
