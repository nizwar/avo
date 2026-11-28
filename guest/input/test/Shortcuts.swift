import AppKit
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
func check(_ letter: String, macKey: UInt16, androidKey: UInt32, action: Selector,
           selection: NSRange = NSRange(location: 0, length: 2), beforeKey: AvoInputEdit.Action?) {
    for menu in [false, true] {
        let session = "\(letter)-\(selection)-\(menu ? "menu" : "keyboard")"
        view.avoInputEditorChanged(AvoInputEditorState(session: session, ack: 0, start: 1, end: 1,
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
func checkHeldKeys() {
    var edits: [AvoInputEdit] = []
    var raw: [KeyEvent] = []
    view.sendEdit = { edits.append($0) }
    view.send = { if case let .key(key) = $0 { raw.append(key) } }

    func focus(_ session: String, generation: Int = 0, ack: Int = 0) {
        view.avoInputEditorChanged(AvoInputEditorState(session: session, generation: generation, ack: ack,
                                                      start: 0, end: 0, markStart: -1, markEnd: -1))
    }
    func left(_ type: NSEvent.EventType, repeatKey: Bool = false, flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                                     isARepeat: repeatKey, keyCode: 123)!
        if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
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
    view.avoInputEditorChanged(nil)
    view.releaseAll()
    left(.keyUp)
    precondition(edits.count == 7 && raw.isEmpty)

    let rightOption: NSEvent.ModifierFlags = [.option, .init(rawValue: 0x40)]
    left(.keyDown, flags: rightOption)
    focus("third")
    left(.keyDown, repeatKey: true, flags: rightOption)
    view.releaseAll()
    left(.keyDown, repeatKey: true)
    left(.keyUp)
    precondition(raw.map(\.action) == [.down, .down, .up] && raw.map(\.repeatCount) == [0, 1, 0])
    precondition(raw.allSatisfy { $0.keyCode == 21 && $0.scanCode == 105 })
    precondition(raw.map(\.metaState) == [0x22, 0x22, 0])
    precondition(edits.count == 7)
}
checkHeldKeys()
print("Avo Input Mac keyboard tests passed")
