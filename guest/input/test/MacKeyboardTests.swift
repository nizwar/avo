import AppKit
import AvoKeymap
import AvoKeymapUI
import AvoProtocol
@testable import AvoKit
@testable import AvoWindowHost

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                      styleMask: [.titled], backing: .buffered, defer: true)
let view = DisplayView(renderer: MetalRenderer()!)
window.contentView = view
precondition(window.makeFirstResponder(view))

@MainActor
func checkCandidatePosition() {
    let originalSize = window.contentLayoutRect.size
    let originalDisplay = view.displaySize
    defer {
        window.setContentSize(originalSize)
        view.setDisplaySize(originalDisplay)
        view.inputEditorChanged(nil)
    }
    view.setDisplaySize(CGSize(width: 600, height: 400))
    for windowSize in [CGSize(width: 300, height: 200), CGSize(width: 500, height: 260)] {
        window.setContentSize(windowSize)
        view.layoutSubtreeIfNeeded()
        let picture = view.displayRect
        for (x, y) in [(60, 20), (60, 340), (0, 20), (600, 340)] {
            let anchor = AvoInputEditorState.CursorAnchor(index: 3, rect: .init(x: x, y: y, width: 0, height: 20))
            view.inputEditorChanged(.init(session: "position", ack: 0, start: 3, end: 3, markStart: -1, markEnd: -1,
                                          cursorAnchor: anchor))
            var actual = NSRange()
            let screen = view.firstRect(forCharacterRange: NSRange(location: 3, length: 0), actualRange: &actual)
            let rect = view.convert(window.convertFromScreen(screen), from: nil)
            precondition(abs(rect.minX - (picture.minX + CGFloat(x) * picture.width / 600)) < 0.01)
            precondition(abs(rect.maxY - (picture.maxY - CGFloat(y) * picture.height / 400)) < 0.01)
            precondition(abs(rect.height - picture.height / 20) < 0.01 && actual == NSRange(location: 3, length: 0))
        }
    }
    let picture = view.displayRect
    let click = NSPoint(x: picture.minX + 20, y: picture.maxY - 20)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: view.convert(click, to: nil), modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
    }
    view.inputEditorChanged(.init(session: "no-geometry", ack: 0, start: 0, end: 0, markStart: -1, markEnd: -1))
    let fallback = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
    let local = view.convert(window.convertFromScreen(fallback), from: nil)
    precondition(abs(local.minX - click.x) < 0.01 && abs(local.midY - click.y) < 0.01)
}
checkCandidatePosition()

@MainActor
func check(_ letter: String, macKey: UInt16, androidKey: UInt32, action: Selector,
           selection: NSRange = NSRange(location: 0, length: 2), beforeKey: AvoInputEdit.Action?) {
    for menu in [false, true] {
        let session = "\(letter)-\(selection)-\(menu ? "menu" : "keyboard")"
        view.inputEditorChanged(AvoInputEditorState(session: session, ack: 0, start: 1, end: 1,
                                                    markStart: -1, markEnd: -1, offset: 0, text: "AB"))
        var edits: [AvoInputEdit] = []
        view.sendEdit = { edits.append($0) }
        view.setMarkedText("かな", selectedRange: selection,
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        if menu {
            precondition(app.sendAction(action, to: view, from: nil))
        } else {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: letter, charactersIgnoringModifiers: letter,
                                         isARepeat: false, keyCode: macKey)!
            precondition(view.performKeyEquivalent(with: event))
        }
        let expected: [AvoInputEdit.Action] = [.mark] + [beforeKey].compactMap { $0 } + [.keyDown, .keyUp]
        precondition(edits.map(\.action) == expected, session)
        precondition(edits.suffix(2).allSatisfy { $0.keyCode == androidKey && ($0.metaState ?? 0) & 0x1000 != 0 }, session)
        precondition(view.hasMarkedText() == (beforeKey == nil), session)
        if beforeKey == .commit {
            precondition(edits[1].text == "かな" && view.selectedRange() == NSRange(location: 3, length: 0), session)
        }
    }
}
check("v", macKey: 9, androidKey: 50, action: #selector(DisplayView.paste(_:)), beforeKey: .commit)
check("a", macKey: 0, androidKey: 29, action: #selector(DisplayView.selectAll(_:)), beforeKey: .finish)
check("c", macKey: 8, androidKey: 31, action: #selector(DisplayView.copy(_:)), beforeKey: nil)
check("x", macKey: 7, androidKey: 52, action: #selector(DisplayView.cut(_:)), beforeKey: .finish)
check("x", macKey: 7, androidKey: 52, action: #selector(DisplayView.cut(_:)),
      selection: NSRange(location: 2, length: 0), beforeKey: nil)

@MainActor
func checkCommandLayouts() {
    var edits: [AvoInputEdit] = []
    var raw: [KeyEvent] = []
    var text: [String] = []
    var shortcuts: [(UInt32, UInt32)] = []
    view.sendEdit = { edits.append($0) }
    view.send = {
        if case let .key(event) = $0 { raw.append(event) }
        if case let .text(_, value) = $0 { text.append(value) }
    }
    view.sendKeyShortcut = { shortcuts.append(($0, $1)) }
    defer { view.sendKeyShortcut = nil }
    for attached in [true, false] {
        view.inputEditorChanged(attached ? AvoInputEditorState(session: "layouts", ack: 0, start: 0, end: 0,
                                                               markStart: -1, markEnd: -1) : nil)
        func check(_ position: UInt16, _ text: String, basic: String, flags: NSEvent.ModifierFlags = .command,
                   expected: UInt32?) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: basic, isARepeat: false, keyCode: position)!
            edits.removeAll()
            raw.removeAll()
            shortcuts.removeAll()
            let claimed = view.performKeyEquivalent(with: event)
            precondition(claimed == (expected != nil))
            guard let expected else { precondition(edits.isEmpty && shortcuts.isEmpty); return }
            let meta = flags.contains(.shift) ? MacShortcuts.ctrl | MacShortcuts.shift : MacShortcuts.ctrl
            if !attached {
                precondition(edits.isEmpty && shortcuts.isEmpty && raw.map(\.action) == [.down, .up])
                precondition(raw.allSatisfy { $0.keyCode == expected && $0.metaState == meta })
            } else if expected == KeyboardMapping.androidKeyCode(for: .slash) {
                precondition(edits.isEmpty && shortcuts.count == 1 && shortcuts[0] == (expected, meta))
            } else {
                precondition(shortcuts.isEmpty && edits.map(\.action) == [.keyDown, .keyUp])
                precondition(edits.allSatisfy { $0.keyCode == expected && $0.metaState == meta })
            }
        }
        check(0x10, "z", basic: "z", expected: 54)                          // German ⌘Z, US Y position
        check(0x10, "z", basic: "Z", flags: [.command, .shift], expected: 54)
        check(0x0c, "a", basic: "a", expected: 29)                          // French ⌘A, US Q position
        check(0x00, "q", basic: "q", expected: nil)                         // French Quit belongs to the menu
        check(0x2f, "v", basic: "v", expected: 50)                          // Dvorak ⌘V, US period position
        check(0x21, "/", basic: "/", expected: 76)                          // Dvorak ⌘/, US bracket position
        check(0x09, "v", basic: "k", expected: 50)                          // Dvorak–QWERTY ⌘
        check(0x09, "v", basic: "м", expected: 50)                          // Russian

        edits.removeAll()
        raw.removeAll()
        text.removeAll()
        shortcuts.removeAll()
        sendKey(.keyDown, 0x2f, "v")
        sendKey(.keyUp, 0x2f, "v")
        sendKey(.keyDown, 0x0c, "a")
        sendKey(.keyUp, 0x0c, "a")
        precondition(shortcuts.isEmpty && raw.isEmpty)
        if attached {
            precondition(text.isEmpty && edits.map(\.action) == [.commit, .commit] && edits.map(\.text) == ["v", "a"])
        } else {
            precondition(edits.isEmpty && text == ["v", "a"])
        }
    }
}
checkCommandLayouts()

@MainActor
func sendKey(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String,
             repeatKey: Bool = false, flags: NSEvent.ModifierFlags = []) {
    let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                 characters: characters, charactersIgnoringModifiers: characters,
                                 isARepeat: repeatKey, keyCode: code)!
    switch type {
    case .keyDown: view.keyDown(with: event)
    case .keyUp: view.keyUp(with: event)
    case .flagsChanged: view.flagsChanged(with: event)
    default: preconditionFailure("Unexpected keyboard event")
    }
}

@MainActor
func checkFieldHandoff() {
    var edits: [AvoInputEdit] = []
    var text: [String] = []
    view.sendEdit = { edits.append($0) }
    view.send = { if case let .text(_, value) = $0 { text.append(value) } }
    func ready(_ session: String) {
        view.inputEditorChanged(AvoInputEditorState(session: session, ack: 0, start: 1, end: 1,
                                                    markStart: -1, markEnd: -1, offset: 0, text: "AB"))
    }
    func typeN() {
        sendKey(.keyDown, 0x2d, "n")
        sendKey(.keyUp, 0x2d, "n")
    }
    ready("old")
    view.inputEditorChanged(.attaching(session: "new"))
    typeN()
    view.insertText("你", replacementRange: NSRange(location: 1, length: 1))
    precondition(edits.isEmpty && text == ["n", "你"])
    ready("new")
    typeN()
    precondition(edits.map(\.text) == ["n"] && edits[0].sequence == 1 && edits[0].session == "new")
    edits.removeAll()
    text.removeAll()

    view.inputEditorChanged(.attaching(session: "superseded"))
    typeN()
    view.inputEditorChanged(.attaching(session: "other-window"))
    typeN()
    view.inputEditorChanged(nil)
    typeN()
    let implicit = NSRange(location: NSNotFound, length: 0)
    view.insertText("👩🏽‍💻", replacementRange: implicit) // Character Viewer or dictation
    precondition(edits.isEmpty && text == ["n", "n", "n", "👩🏽‍💻"])
    text.removeAll()
    view.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: implicit)
    view.inputEditorChanged(nil)
    ready("during-preedit")
    precondition(view.hasMarkedText() && edits.isEmpty && text.isEmpty)
    view.insertText("你好", replacementRange: implicit)
    typeN()
    precondition(text == ["你好"] && edits.map(\.text) == ["n"] && edits[0].session == "during-preedit")
    precondition(edits[0].sequence == 1 && !view.hasMarkedText())
}
checkFieldHandoff()

@MainActor
func checkCapsLockHandoff() {
    var raw: [KeyEvent] = []
    var text: [String] = []
    view.send = {
        if case let .key(key) = $0 { raw.append(key) }
        if case let .text(_, value) = $0 { text.append(value) }
    }
    view.inputEditorChanged(AvoInputEditorState(session: "caps", ack: 0, start: 0, end: 0,
                                                markStart: -1, markEnd: -1))
    sendKey(.flagsChanged, 0x39, "", flags: .capsLock)
    precondition(raw.isEmpty)
    view.inputEditorChanged(nil)
    sendKey(.keyDown, 0, "A", flags: .capsLock)
    sendKey(.keyUp, 0, "A", flags: .capsLock)
    sendKey(.flagsChanged, 0x39, "")
    sendKey(.flagsChanged, 0x39, "", flags: .capsLock)
    precondition(raw.isEmpty && text == ["A"])
}
checkCapsLockHandoff()

@MainActor
func checkKeypadEnter() {
    var edits: [AvoInputEdit] = []
    var raw: [KeyEvent] = []
    view.sendEdit = { edits.append($0) }
    view.send = { if case let .key(key) = $0 { raw.append(key) } }
    func enter(_ type: NSEvent.EventType, repeatKey: Bool = false) {
        sendKey(type, 0x4c, "\u{3}", repeatKey: repeatKey, flags: .numericPad)
    }

    view.inputEditorChanged(AvoInputEditorState(session: "keypad", ack: 0, start: 0, end: 0,
                                                markStart: -1, markEnd: -1))
    sendKey(.keyDown, 0x53, "1", flags: .numericPad)
    sendKey(.keyUp, 0x53, "1", flags: .numericPad)
    enter(.keyDown)
    enter(.keyDown, repeatKey: true)
    enter(.keyUp)
    precondition(edits.map(\.action) == [.commit, .keyDown, .keyDown, .keyUp] && edits[0].text == "1")
    precondition(edits.map(\.sequence) == [1, 2, 3, 4] && edits.dropFirst().allSatisfy { $0.keyCode == 160 })
    precondition(edits[2].repeatCount == 1 && raw.isEmpty)

    view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                       replacementRange: NSRange(location: NSNotFound, length: 0))
    edits.removeAll()
    enter(.keyDown)
    enter(.keyUp)
    precondition(!edits.contains { $0.keyCode != nil } && raw.isEmpty)

    view.inputEditorChanged(nil)
    enter(.keyDown)
    enter(.keyUp)
    precondition(raw.map(\.action) == [.down, .up] && raw.allSatisfy { $0.keyCode == 160 })
}
checkKeypadEnter()

@MainActor
func checkHeldKeys() {
    var edits: [AvoInputEdit] = []
    var raw: [KeyEvent] = []
    view.sendEdit = { edits.append($0) }
    view.send = { if case let .key(key) = $0 { raw.append(key) } }

    func focus(_ session: String, generation: Int = 0, ack: Int = 0) {
        view.inputEditorChanged(AvoInputEditorState(session: session, generation: generation, ack: ack,
                                                    start: 0, end: 0, markStart: -1, markEnd: -1))
    }
    func left(_ type: NSEvent.EventType, repeatKey: Bool = false, flags: NSEvent.ModifierFlags = []) {
        sendKey(type, 123, "\u{f702}", repeatKey: repeatKey, flags: flags)
    }
    func deleteWord(_ type: NSEvent.EventType, repeatKey: Bool = false) {
        sendKey(type, 51, "\u{7f}", repeatKey: repeatKey, flags: .option)
    }

    focus("first")
    left(.keyDown)
    for _ in 0..<3 { left(.keyDown, repeatKey: true) }
    focus("first", generation: 1, ack: 4)
    left(.keyUp)
    precondition(edits.map(\.action) == [.keyDown, .keyDown, .keyDown, .keyDown, .keyUp])
    precondition(edits.compactMap(\.repeatCount) == [0, 1, 2, 3, 0])

    left(.keyDown)
    focus("second")
    left(.keyDown, repeatKey: true)
    left(.keyUp)
    precondition(edits.count == 6 && edits.allSatisfy { $0.session == "first" })
    left(.keyDown)
    precondition(edits.last?.session == "second" && edits.last?.sequence == 1 && edits.last?.repeatCount == 0)
    view.inputEditorChanged(nil)
    view.releaseAll()
    left(.keyUp)
    precondition(edits.count == 7 && raw.isEmpty)

    let rightShift: NSEvent.ModifierFlags = [.shift, .init(rawValue: 0x04)]
    left(.keyDown, flags: rightShift)
    focus("third")
    left(.keyDown, repeatKey: true, flags: rightShift)
    view.releaseAll()
    left(.keyDown, repeatKey: true)
    left(.keyUp)
    precondition(raw.map(\.action) == [.down, .down, .up] && raw.map(\.repeatCount) == [0, 1, 0])
    precondition(raw.allSatisfy { $0.keyCode == 21 })
    precondition(raw.map(\.metaState) == [0x81, 0x81, 0])
    precondition(edits.count == 7)

    edits.removeAll()
    raw.removeAll()
    focus("delete-before-switch")
    deleteWord(.keyDown)
    deleteWord(.keyDown, repeatKey: true)
    focus("delete-after-switch")
    deleteWord(.keyDown, repeatKey: true)
    deleteWord(.keyUp)
    precondition(edits.map(\.action) == [.keyDown, .keyUp, .keyDown, .keyUp])
    precondition(edits.allSatisfy { $0.session == "delete-before-switch" && $0.keyCode == 67 })

    deleteWord(.keyDown)
    view.releaseAll()
    deleteWord(.keyDown, repeatKey: true)
    deleteWord(.keyUp)
    precondition(edits.count == 6 && edits.suffix(2).map(\.sequence) == [1, 2] && raw.isEmpty)
}
checkHeldKeys()

@MainActor
func checkResponderChange() {
    let localEditor = NSTextView()
    view.addSubview(localEditor)
    defer { localEditor.removeFromSuperview() }
    var raw: [KeyEvent] = []
    var edits: [AvoInputEdit] = []
    view.send = { if case let .key(key) = $0 { raw.append(key) } }
    view.sendEdit = { edits.append($0) }

    view.inputEditorChanged(nil)
    sendKey(.keyDown, 123, "\u{f702}")
    precondition(window.makeFirstResponder(localEditor))
    precondition(raw.map(\.action) == [.down, .up] && raw.allSatisfy { $0.keyCode == 21 })
    precondition(window.makeFirstResponder(view))
    sendKey(.keyDown, 123, "\u{f702}", repeatKey: true)
    sendKey(.keyUp, 123, "\u{f702}")
    precondition(raw.count == 2)

    view.inputEditorChanged(AvoInputEditorState(session: "responder", ack: 0, start: 0, end: 0,
                                                markStart: -1, markEnd: -1))
    let implicit = NSRange(location: NSNotFound, length: 0)
    view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicit)
    precondition(window.makeFirstResponder(view) && view.hasMarkedText())
    precondition(window.makeFirstResponder(localEditor))
    precondition(!view.hasMarkedText() && edits.map(\.action) == [.mark, .finish] && edits.last?.afterMark == 1)
    let wholeField = NSRange(location: 0, length: NSNotFound)
    precondition(view.attributedSubstring(forProposedRange: wholeField, actualRange: nil)?.string == "かな")
    view.releaseAll()
    precondition(window.makeFirstResponder(view))
    view.insertText("新", replacementRange: implicit)
    precondition(edits.map(\.action) == [.mark, .finish, .commit] && edits.last?.afterMark == nil)

    view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: implicit)
    let cancelledMark = edits.last?.sequence
    view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    precondition(edits.suffix(2).map(\.action) == [.mark, .cancel] && edits.last?.afterMark == cancelledMark)
    precondition(!view.hasMarkedText())
    precondition(view.attributedSubstring(forProposedRange: wholeField, actualRange: nil)?.string == "かな新")

    view.inputEditorChanged(AvoInputEditorState(session: "editor-owned", ack: 0, start: 2, end: 2,
                                                markStart: 1, markEnd: 3, offset: 0, text: "ABC"))
    precondition(!view.hasMarkedText() && view.markedRange().location == NSNotFound)
    edits.removeAll()
    precondition(window.makeFirstResponder(localEditor))
    precondition(edits.isEmpty)
    precondition(window.makeFirstResponder(view))
}
checkResponderChange()

@MainActor
func checkGameModeDuringKeyPress() {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
    let store = KeymapStore(profileURL: url, bundledDirectory: nil, usable: { nil },
                            gameMode: { false }, setGameMode: { _ in })
    let layout = KeymapTemplate.fps.layout(aspect: 1.5)
    var profile = KeymapProfile(package: "test.game", name: "Test", controls: layout.controls, fps: layout.fps)
    profile.fps?.cursorToggle = .key(.option)
    let keymap = KeymapController(package: profile.package, displayID: 0, view: view, store: store) { _ in }
    keymap.apply(profile)
    view.keymap = keymap
    defer { keymap.stop(); view.keymap = nil }
    view.inputEditorChanged(nil)
    var raw: [KeyEvent] = []
    var text: [String] = []
    view.send = {
        if case let .key(key) = $0 { raw.append(key) }
        if case let .text(_, value) = $0 { text.append(value) }
    }

    sendKey(.keyDown, 49, " ")
    sendKey(.flagsChanged, 58, "", flags: .option)
    keymap.setGameMode(true)
    sendKey(.keyDown, 49, " ", repeatKey: true, flags: .option)
    sendKey(.keyUp, 49, " ", flags: .option)
    sendKey(.flagsChanged, 58, "")
    precondition(raw.isEmpty && text == [" ", " "])
    view.releaseAll()
    precondition(raw.isEmpty)
}
checkGameModeDuringKeyPress()
print("Avo Input Mac keyboard tests passed")
