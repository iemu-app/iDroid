// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The keyboard messages on the wire, the mirror of the guest's editor (typing,
// composition, deletion, autocorrection, and which reports it takes) and the
// device keyboard's traits for Android's editor types.
struct GuestKeyboardTests {
    private func roundTrip(_ message: HostServicesMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try message.frame())
        return try #require(messages.first)
    }

    @Test func everyKeyboardMessageSurvivesItsFrame() throws {
        let messages: [HostServicesMessage] = [
            .keyboard(.start(
                GuestKeyboardEditor(inputType: 0x4001, imeOptions: 6, action: 6, actionLabel: "Go", hint: "Search"),
                GuestKeyboardContext(before: "你好", selected: "", after: " world", composing: 0..<2, sequence: 4))),
            .keyboard(.selection(GuestKeyboardContext(before: "a", selected: "b", after: "c", sequence: 9))),
            .keyboard(.cursor(x: 10, y: 20, width: 1, height: 30)),
            .keyboard(.hide),
            .keyboardEdit(.commit("ㄅ"), sequence: 1),
            .keyboardEdit(.compose("ㄋㄧˇ"), sequence: 2),
            .keyboardEdit(.finish, sequence: 3),
            .keyboardEdit(.replace(before: 3, after: 0, text: "the "), sequence: 4),
            .keyboardEdit(.delete, sequence: 5),
            .keyboardEdit(.key(code: 21, meta: 1), sequence: 6),
            .keyboardHeight(pixels: 640),
            .keyboardDismissed,
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    private func editing(_ before: String = "", _ after: String = "", type: Int = 1, action: Int = 0) -> GuestTextMirror {
        var mirror = GuestTextMirror()
        mirror.start(GuestKeyboardEditor(inputType: type, action: action),
                     GuestKeyboardContext(before: before, after: after))
        return mirror
    }

    @Test func typingInsertsAtTheCaretAndNumbersEachEdit() {
        var mirror = editing("ab", "cd")
        let first = mirror.insert("X")
        let second = mirror.insert("Y")
        #expect(first == (.commit("X"), 1) && second == (.commit("Y"), 2))
        #expect(mirror.text == "abXYcd" && mirror.selection == 4..<4)
    }

    @Test func aNewlineThatIsTheEditorsActionLeavesTheText() {
        var single = editing("ab", type: 1, action: 3)
        _ = single.insert("\n")
        #expect(single.text == "ab")
        var multi = editing("ab", type: 0x20001, action: 3)
        _ = multi.insert("\n")
        #expect(multi.text == "ab\n")
    }

    @Test func compositionReplacesItselfAndIsKeptWhenFinished() throws {
        var mirror = editing("說", "。")
        let first = mirror.setMarked("ㄋ", selected: 1..<1)
        let second = mirror.setMarked("ㄋㄧˇ", selected: 3..<3)
        #expect(first == (.compose("ㄋ"), 1) && second == (.compose("ㄋㄧˇ"), 2))
        #expect(mirror.text == "說ㄋㄧˇ。" && mirror.marked == 1..<4 && mirror.selection == 4..<4)
        // A choice from the candidates is typed over the composition.
        let chosen = mirror.insert("你")
        #expect(chosen == (.commit("你"), 3))
        #expect(mirror.text == "說你。" && mirror.marked == nil && mirror.selection == 2..<2)
        _ = mirror.setMarked("ㄏ", selected: 1..<1)
        let unmarked = mirror.unmark()
        let finished = try #require(unmarked)
        #expect(finished == (.finish, 5))
        #expect(mirror.text == "說你ㄏ。" && mirror.selection == 3..<3)
        let again = mirror.unmark()
        #expect(again == nil)
        _ = mirror.setMarked("ㄏ", selected: 1..<1)
        _ = mirror.setMarked("", selected: 0..<0)
        #expect(mirror.text == "說你ㄏ。" && mirror.marked == nil)
    }

    @Test func deletingRemovesTheSelectionOrAWholeCharacter() {
        var mirror = editing("a😀")
        let deleted = mirror.deleteBackward()
        #expect(deleted == (.delete, 1))
        #expect(mirror.text == "a" && mirror.selection == 1..<1)
        var selected = GuestTextMirror()
        selected.start(GuestKeyboardEditor(inputType: 1), GuestKeyboardContext(before: "x", selected: "yz", after: "w"))
        _ = selected.deleteBackward()
        #expect(selected.text == "xw" && selected.selection == 1..<1)
        var empty = editing()
        let nothing = empty.deleteBackward()
        #expect(nothing == (.delete, 1))
        #expect(empty.text.isEmpty)
    }

    @Test func anAutocorrectionTypesTheGapAfterItAgain() {
        var mirror = editing("I teh ")
        let (edit, sequence) = mirror.replace(2..<5, with: "the")
        #expect(edit == .replace(before: 4, after: 0, text: "the ") && sequence == 1)
        #expect(mirror.text == "I the " && mirror.selection == 6..<6)
    }

    @Test func reportsBehindAnEditOrDuringCompositionAreSetAside() {
        var mirror = editing("ab")
        _ = mirror.insert("c")
        _ = mirror.insert("d")
        // The guest has applied only the first edit.
        let behind = mirror.report(GuestKeyboardContext(before: "abc", sequence: 1))
        #expect(!behind && mirror.text == "abcd")
        // The application changed the text after the last edit.
        let changed = mirror.report(GuestKeyboardContext(before: "ABCD", sequence: 2))
        #expect(changed && mirror.text == "ABCD")
        let same = mirror.report(GuestKeyboardContext(before: "ABCD", sequence: 2))
        #expect(!same)
        _ = mirror.setMarked("ㄅ", selected: 1..<1)
        let composing = mirror.report(GuestKeyboardContext(before: "ABCDㄅ", composing: 4..<5, sequence: 3))
        #expect(!composing)
        _ = mirror.unmark()
        // Once the composition is finished, reports count again.
        let kept = mirror.report(GuestKeyboardContext(before: "ABCDㄅ!", sequence: 4))
        #expect(kept && mirror.marked == nil && mirror.selection == 6..<6)
    }

    @Test func theKeyboardsSelectionMovesAreArrowPressesPerCharacter() {
        // "ab👋" then " c": the wave is one character of two units.
        var mirror = editing("ab👋", " c")
        let left = GuestKeyboardEdit.key(code: 21, meta: 0), right = GuestKeyboardEdit.key(code: 22, meta: 0)
        let shiftLeft = GuestKeyboardEdit.key(code: 21, meta: 0x41)
        let shiftRight = GuestKeyboardEdit.key(code: 22, meta: 0x41)

        var edits = mirror.select(1..<1)
        #expect(edits.map(\.0) == [left, left])
        #expect(edits.map(\.1) == [1, 2])
        #expect(mirror.selection == 1..<1)

        edits = mirror.select(4..<4)
        #expect(edits.map(\.0) == [right, right])
        #expect(mirror.selection == 4..<4)

        // From the caret back over the wave, and on to the end of the text.
        #expect(mirror.select(2..<4).map(\.0) == [shiftLeft])
        #expect(mirror.selection == 2..<4)
        // The same start: Shift moves the end.
        #expect(mirror.select(2..<6).map(\.0) == [shiftRight, shiftRight])
        // An arrow collapses the selection to the end it points at.
        #expect(mirror.select(6..<6).map(\.0) == [right])
        #expect(mirror.select(0..<1).map(\.0) == [left, left, left, left, left, shiftRight])
        #expect(mirror.selection == 0..<1)
        #expect(mirror.select(0..<1).isEmpty)
    }

    @Test func theTextAroundTheSelectionBoundsTheArrows() {
        let mirror = editing("ab👋", " c")
        #expect(mirror.charactersAround == (3, 2))
        #expect(!mirror.multiLine)
        #expect(editing(type: 0x20001).multiLine)
    }

    @Test func theSelectionStaysWhileTextIsComposedOrNoEditorIsOpen() {
        var mirror = editing("ab")
        _ = mirror.setMarked("ㄋ", selected: 1..<1)
        #expect(mirror.select(0..<0).isEmpty)
        var closed = GuestTextMirror()
        #expect(closed.select(0..<0).isEmpty)
    }

    @Test func traitsFollowTheEditorsTypeAndAction() {
        let plain = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 0x4001, action: 3))
        #expect(plain.layout == .text && plain.capitalization == .sentences && plain.returnKey == .search)
        #expect(plain.autocorrection == nil && !plain.secure)
        let password = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 0x81, action: 6))
        #expect(password.secure && password.content == .password && password.autocorrection == false)
        #expect(password.returnKey == .done)
        let email = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 0x21, action: 5))
        #expect(email.layout == .email && email.returnKey == .next && email.capitalization == .none)
        let message = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 0x28001, action: 4))
        #expect(message.returnKey == .standard && message.autocorrection == true)
        let noEnterAction = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 1, imeOptions: 0x4000_0004, action: 4))
        #expect(noEnterAction.returnKey == .standard)
        let pin = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 0x12))
        #expect(pin.layout == .numbers && pin.secure)
        let phone = GuestKeyboardTraits(GuestKeyboardEditor(inputType: 3))
        #expect(phone.layout == .numbers && phone.content == .phone)
    }
}
