// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The editor an Android application focused, as `ime.start` describes it:
/// Android's `EditorInfo` fields, which `GuestKeyboardTraits` reads.
public struct GuestKeyboardEditor: Equatable, Sendable {
    public var inputType: Int
    public var imeOptions: Int
    public var action: Int
    public var actionLabel: String?
    public var hint: String?

    public init(inputType: Int, imeOptions: Int = 0, action: Int = 0, actionLabel: String? = nil, hint: String? = nil) {
        self.inputType = inputType
        self.imeOptions = imeOptions
        self.action = action
        self.actionLabel = actionLabel
        self.hint = hint
    }
}

/// The editor's text around its selection as the guest reports it, and the
/// last edit of the host's it had applied (`sequence`). `composing` counts
/// UTF-16 units from the start of `before`.
public struct GuestKeyboardContext: Equatable, Sendable {
    public var before: String
    public var selected: String
    public var after: String
    public var composing: Range<Int>?
    public var sequence: Int

    public init(before: String = "", selected: String = "", after: String = "",
                composing: Range<Int>? = nil, sequence: Int = 0) {
        self.before = before
        self.selected = selected
        self.after = after
        self.composing = composing
        self.sequence = sequence
    }
}

/// What the guest's keyboard service reports.
public enum GuestKeyboardEvent: Equatable, Sendable {
    case start(GuestKeyboardEditor, GuestKeyboardContext)
    case selection(GuestKeyboardContext)
    /// The insertion point on the guest's screen, in its pixels.
    case cursor(x: Int, y: Int, width: Int, height: Int)
    case hide
}

/// An edit for the guest's editor. Positions count UTF-16 units.
public enum GuestKeyboardEdit: Equatable, Sendable {
    /// Typed text; a newline is the editor's action or a new line.
    case commit(String)
    /// Text being composed, with the cursor at its end; empty removes it.
    case compose(String)
    /// Keeps the composed text.
    case finish
    /// Removes `before` units before the selection and `after` after it,
    /// then types `text`.
    case replace(before: Int, after: Int, text: String)
    /// The delete (backspace) key.
    case delete
    /// An Android key code with an Android meta state.
    case key(code: Int, meta: Int)
}

/// The editor's text as the host shows it to the device's keyboard: what the
/// guest last reported, with the host's own edits applied ahead of the
/// guest's reports of them. A report older than the last edit the host sent
/// is set aside, since that edit has not reached the editor yet; so is every
/// report while text is being composed here, where the device's keyboard owns
/// the composition.
public struct GuestTextMirror: Equatable, Sendable {
    public private(set) var units: [UInt16] = []
    public private(set) var selection: Range<Int> = 0..<0
    public private(set) var marked: Range<Int>?
    /// The last edit sent.
    public private(set) var sequence = 0
    public private(set) var editor: GuestKeyboardEditor?

    public init() {}

    public var text: String { String(decoding: units, as: UTF16.self) }

    public func text(in range: Range<Int>) -> String {
        let clamped = range.clamped(to: 0..<units.count)
        return String(decoding: units[clamped], as: UTF16.self)
    }

    /// A new editor: the report replaces everything.
    public mutating func start(_ editor: GuestKeyboardEditor, _ context: GuestKeyboardContext) {
        self.editor = editor
        sequence = max(sequence, context.sequence)
        load(context)
    }

    /// The guest's report of its editor. Answers whether the mirror changed.
    public mutating func report(_ context: GuestKeyboardContext) -> Bool {
        guard context.sequence >= sequence, marked == nil else { return false }
        let previous = self
        load(context)
        return self != previous
    }

    public mutating func end() {
        editor = nil
        units = []
        selection = 0..<0
        marked = nil
    }

    private mutating func load(_ context: GuestKeyboardContext) {
        let before = Array(context.before.utf16)
        let selected = Array(context.selected.utf16)
        units = before + selected + Array(context.after.utf16)
        selection = before.count..<(before.count + selected.count)
        marked = context.composing.flatMap { $0.lowerBound >= 0 && $0.upperBound <= units.count ? $0 : nil }
    }

    /// Whether a newline is the editor's action rather than text.
    private var newlineIsAction: Bool {
        guard let editor else { return false }
        let textClass = editor.inputType & 0xf == 1
        let multiLine = textClass && editor.inputType & 0x20000 != 0
        let noEnterAction = editor.imeOptions & 0x4000_0000 != 0
        return !multiLine && !noEnterAction && editor.action > 1
    }

    private mutating func next(_ edit: GuestKeyboardEdit) -> (GuestKeyboardEdit, Int) {
        sequence += 1
        return (edit, sequence)
    }

    private mutating func replace(_ range: Range<Int>, with new: [UInt16]) {
        units.replaceSubrange(range, with: new)
        let end = range.lowerBound + new.count
        selection = end..<end
    }

    public mutating func insert(_ text: String) -> (GuestKeyboardEdit, Int) {
        if !(text == "\n" && newlineIsAction) {
            replace(marked ?? selection, with: Array(text.utf16))
        }
        marked = nil
        return next(.commit(text))
    }

    /// Composed text; `selected` is where the device's keyboard puts the
    /// cursor within it, which the mirror keeps (the guest puts it at the end).
    public mutating func setMarked(_ text: String, selected: Range<Int>) -> (GuestKeyboardEdit, Int) {
        let new = Array(text.utf16)
        let range = marked ?? selection
        units.replaceSubrange(range, with: new)
        if new.isEmpty {
            marked = nil
            selection = range.lowerBound..<range.lowerBound
        } else {
            marked = range.lowerBound..<(range.lowerBound + new.count)
            let clamped = selected.clamped(to: 0..<new.count)
            selection = (range.lowerBound + clamped.lowerBound)..<(range.lowerBound + clamped.upperBound)
        }
        return next(.compose(text))
    }

    public mutating func unmark() -> (GuestKeyboardEdit, Int)? {
        guard let marked else { return nil }
        self.marked = nil
        selection = marked.upperBound..<marked.upperBound
        return next(.finish)
    }

    public mutating func deleteBackward() -> (GuestKeyboardEdit, Int) {
        if !selection.isEmpty {
            replace(selection, with: [])
        } else if selection.lowerBound > 0 {
            var start = selection.lowerBound - 1
            if start > 0, UTF16.isTrailSurrogate(units[start]), UTF16.isLeadSurrogate(units[start - 1]) {
                start -= 1
            }
            replace(start..<selection.lowerBound, with: [])
        }
        marked = nil
        return next(.delete)
    }

    /// The device's keyboard replaced `range` (an autocorrection), with the
    /// caret where it is: everything from the range to the caret is typed
    /// again, so the units between them stay.
    public mutating func replace(_ range: Range<Int>, with text: String) -> (GuestKeyboardEdit, Int) {
        let range = range.clamped(to: 0..<units.count)
        let caret = selection.lowerBound
        let low = min(range.lowerBound, caret)
        let high = max(range.upperBound, selection.upperBound)
        let typed = Array(units[low..<range.lowerBound]) + Array(text.utf16) + Array(units[range.upperBound..<high])
        let before = caret - low
        let after = high - selection.upperBound
        replace(low..<high, with: typed)
        marked = nil
        return next(.replace(before: before, after: after, text: String(decoding: typed, as: UTF16.self)))
    }

    public mutating func key(code: Int, meta: Int) -> (GuestKeyboardEdit, Int) {
        next(.key(code: code, meta: meta))
    }

    private static let left = 21, right = 22, shift = 0x41

    /// The characters before the selection and after it: as many arrow
    /// presses as the editor's text can take before one leaves the editor.
    public var charactersAround: (before: Int, after: Int) {
        (characters(0, selection.lowerBound), characters(selection.upperBound, units.count))
    }

    /// Whether the editor takes more than one line, where up and down move
    /// the cursor rather than the focus.
    public var multiLine: Bool {
        guard let editor else { return false }
        return editor.inputType & 0xf == 1 && editor.inputType & 0x20000 != 0
    }

    /// The characters (grapheme clusters) between two offsets.
    private func characters(_ from: Int, _ to: Int) -> Int {
        let range = min(from, to)..<max(from, to)
        return String(decoding: units[range.clamped(to: 0..<units.count)], as: UTF16.self).count
    }

    private mutating func arrows(from: Int, to: Int, meta: Int) -> [(GuestKeyboardEdit, Int)] {
        let code = to < from ? Self.left : Self.right
        return (0..<characters(from, to)).map { _ in next(.key(code: code, meta: meta)) }
    }

    /// The device's keyboard moved the selection to `target` (its arrow keys,
    /// or the trackpad of its space bar). Android owns the selection, so the
    /// move goes to its editor as arrow presses, one per character, with Shift
    /// for a range, and the mirror shows the target until the guest reports.
    /// A selection made in a range starts at its lower end. Nothing moves
    /// while text is composed.
    public mutating func select(_ target: Range<Int>) -> [(GuestKeyboardEdit, Int)] {
        let target = target.clamped(to: 0..<units.count)
        guard editor != nil, marked == nil, target != selection else { return [] }
        var edits: [(GuestKeyboardEdit, Int)] = []
        var caret = selection.lowerBound
        if !selection.isEmpty {
            if !target.isEmpty, target.lowerBound == selection.lowerBound {
                // The same start: Shift moves the selection's end.
                edits = arrows(from: selection.upperBound, to: target.upperBound, meta: Self.shift)
                selection = target
                return edits
            }
            // An arrow first collapses a selection to the end it points at.
            let toward = target.lowerBound <= selection.lowerBound ? Self.left : Self.right
            edits.append(next(.key(code: toward, meta: 0)))
            caret = toward == Self.left ? selection.lowerBound : selection.upperBound
        }
        if target.isEmpty {
            edits += arrows(from: caret, to: target.lowerBound, meta: 0)
        } else if caret == target.upperBound {
            edits += arrows(from: caret, to: target.lowerBound, meta: Self.shift)
        } else {
            edits += arrows(from: caret, to: target.lowerBound, meta: 0)
            edits += arrows(from: target.lowerBound, to: target.upperBound, meta: Self.shift)
        }
        selection = target
        return edits
    }
}

/// How the device's keyboard should look for an Android editor: its
/// `inputType` class, variation and flags and its `imeOptions` action.
public struct GuestKeyboardTraits: Equatable, Sendable {
    public enum Layout: Equatable, Sendable { case text, url, email, numbers }
    public enum Capitalization: Equatable, Sendable { case none, words, sentences, all }
    public enum ReturnKey: Equatable, Sendable { case standard, go, search, send, next, done }
    public enum Content: Equatable, Sendable { case none, url, email, password, name, address, phone }

    public var layout: Layout = .text
    public var capitalization: Capitalization = .none
    /// Nil leaves it to the device.
    public var autocorrection: Bool?
    public var secure = false
    public var returnKey: ReturnKey = .standard
    public var content: Content = .none

    public init(_ editor: GuestKeyboardEditor) {
        let textClass = editor.inputType & 0xf
        let variation = editor.inputType & 0xff0
        let flags = editor.inputType & 0xfff000
        switch textClass {
        case 1:
            if flags & 0x1000 != 0 { capitalization = .all }
            else if flags & 0x2000 != 0 { capitalization = .words }
            else if flags & 0x4000 != 0 { capitalization = .sentences }
            if flags & 0x8_0000 != 0 { autocorrection = false }
            else if flags & 0x8000 != 0 { autocorrection = true }
            switch variation {
            case 0x10: layout = .url; content = .url; autocorrection = false; capitalization = .none
            case 0x20, 0xd0: layout = .email; content = .email; autocorrection = false; capitalization = .none
            case 0x80, 0xe0: secure = true; content = .password; autocorrection = false; capitalization = .none
            case 0x90: content = .password; autocorrection = false; capitalization = .none
            case 0x60: content = .name
            case 0x70: content = .address
            default: break
            }
            if flags & 0x2_0000 != 0 { return }
        case 2:
            layout = .numbers
            autocorrection = false
            if variation == 0x10 { secure = true; content = .password }
        case 3:
            layout = .numbers
            content = .phone
            autocorrection = false
        case 4:
            layout = .numbers
            autocorrection = false
        default:
            autocorrection = false
        }
        if editor.imeOptions & 0x4000_0000 == 0 {
            returnKey = switch editor.action {
            case 2: .go
            case 3: .search
            case 4: .send
            case 5: .next
            case 6: .done
            default: .standard
            }
        }
    }
}
