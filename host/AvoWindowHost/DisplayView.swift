import AppKit
import AvoKeymap
import AvoKeymapUI
import AvoKit
import AvoProtocol

/// Shows one Android display and turns Mac input into Input channel records.
///
/// Order of precedence: the keymap (when the app has a profile), then the
/// default translation (click = touch, trackpad scroll = drag, the mouse
/// wheel by the scroll mode, pinch = two fingers, Esc and two-finger swipe
/// left = Back, typing = committed text).
@MainActor
final class DisplayView: NSView, KeymapDisplay, @preconcurrency NSTextInputClient {
    let renderer: MetalRenderer
    var displayID: UInt32 = 0 {
        didSet { pointer = PointerTranslator(displayID: displayID, width: displaySize.width, height: displaySize.height) }
    }
    /// Size of the Android display in pixels.
    private(set) var displaySize = CGSize(width: 1080, height: 2340)
    var send: ((InputRecord) -> Void)?
    var sendEdit: ((AvoInputEdit) -> Void)?
    var sendKeyShortcut: ((UInt32, UInt32) -> Void)?
    private var editor = InputMethodTextBuffer()
    private var usesStockInputRouting = false
    private var forwardsPhysicalKeys: Bool { usesStockInputRouting && editor.state == nil && attachingEditor == nil }
    private struct AttachingEditor {
        let session: String
        var keysDown: Set<UInt16> = []
        var pendingInput: [(DisplayView) -> Void] = []
    }
    private var attachingEditor: AttachingEditor?
    private var discardingMarkedText = false
    var keymap: KeymapController?
    /// Files dragged from Finder onto the window (copied to /sdcard/Download and shared).
    var onDropFiles: (([URL]) -> Void)?
    /// The mouse wheel, by the scroll mode (WheelScrolling.swift).
    private(set) lazy var wheel = WheelScrollController(view: self)

    private var pointer = PointerTranslator(displayID: 0, width: 1080, height: 2340)
    private var pinchTotal = 0.0
    private var marked: NSAttributedString?
    private var lastClickInDisplay: CGPoint?
    /// Repeats and releases belong to the destination that received the initial press.
    private struct HeldKey {
        let code: UInt32
        let scan: UInt32
        let editorSession: String?
        var repeats: UInt32 = 0
    }
    private var keysDown: [UInt16: HeldKey] = [:]
    /// AppKit text and translated shortcuts can repeat without holding an Android key down.
    private var macKeysDown: Set<UInt16> = []
    /// The left button went down beside the picture: the press moves the
    /// window, and nothing of it reaches Android.
    private var movingWindow = false

    init(renderer: MetalRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        allowedTouchTypes = [.indirect]
        registerForDraggedTypes([.fileURL])
    }

    // MARK: Drag and drop from Finder

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.sharesFiles(Self.draggedFiles(sender)) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.draggedFiles(sender)
        guard Self.sharesFiles(urls) else { return false }
        onDropFiles?(urls)
        return true
    }

    private static func draggedFiles(_ sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Only files go to Android, each copied to its Downloads folder
    /// (DaemonCore.shareFiles): a drop with a folder in it is refused, on
    /// the window as on the app's Dock icon.
    static func sharesFiles(_ urls: [URL]) -> Bool {
        !urls.isEmpty && !urls.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer { renderer.layer }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { !renderer.keysOutBlack }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        // The key mapping editor can take the keyboard while this window stays key.
        releaseKeyboard()
        return true
    }

    func setDisplaySize(_ size: CGSize) {
        displaySize = size
        let events = pointer.resize(width: size.width, height: size.height)
        events.forEach { send?(.touch($0)) }
        wheel.displayChanged()
        keymap?.resize(width: size.width, height: size.height)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        renderer.layer.contentsScale = scale
        // Whole pixels: the renderer and displayRect place the picture in them.
        renderer.layer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        renderer.redraw()
        inputContext?.invalidateCharacterCoordinates()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    // MARK: Coordinates

    /// The rect (in view points) where the picture is drawn: the renderer's
    /// own rule (DisplaySizing.presentationRect) for the frame actually on
    /// screen, a held one during a re-plug included, so touches always land
    /// where the picture is.
    var displayRect: CGRect {
        let drawable = renderer.layer.drawableSize
        let source = renderer.frameSize ?? displaySize
        guard drawable.width > 0, drawable.height > 0, source.width > 0, source.height > 0 else { return bounds }
        let r = DisplaySizing.presentationRect(source: PixelSize(source), target: PixelSize(drawable))
        // Pixels (origin top-left) to points (origin bottom-left), per axis.
        let sx = bounds.width / drawable.width, sy = bounds.height / drawable.height
        return CGRect(x: CGFloat(r.x) * sx, y: (drawable.height - CGFloat(r.y + r.height)) * sy,
                      width: CGFloat(r.width) * sx, height: CGFloat(r.height) * sy)
    }

    /// Converts a window location to display pixels (origin top-left).
    func displayPoint(_ locationInWindow: NSPoint) -> (x: Double, y: Double) {
        let point = convert(locationInWindow, from: nil)
        let rect = displayRect
        let x = (point.x - rect.minX) / rect.width * displaySize.width
        let y = (rect.maxY - point.y) / rect.height * displaySize.height
        return (min(max(x, 0), displaySize.width - 1), min(max(y, 0), displaySize.height - 1))
    }

    private func sendTouches(_ events: [TouchEvent]) {
        for event in events { send?(.touch(event)) }
    }

    /// Focus left the game (the window resigned key, went to the background
    /// or into Picture in Picture, or closed), and the key-ups and mouse-ups
    /// still to come go elsewhere: every key sent down as an Android key
    /// event goes up, and the pointer's and the wheel's fingers lift, so
    /// nothing stays pressed in Android. The key mapping lets go of its own
    /// (KeymapController.focusLost).
    func releaseAll() {
        releaseKeyboard()
        sendTouches(pointer.cancel())
        wheel.interrupt()
    }

    private func releaseKeyboard() {
        attachingEditor?.keysDown.removeAll()
        attachingEditor?.pendingInput.removeAll()
        macKeysDown.removeAll()
        for (_, key) in keysDown.sorted(by: { $0.key < $1.key }) {
            sendKey(key, down: false, meta: 0)
        }
        if usesStockInputRouting {
            // Finish the word where Android already displays it when focus leaves the Mac window.
            if hasMarkedText() { sendEditorAction(.finish) }
            resetMacComposition()
        }
        keysDown.removeAll()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // The wheel's finger lets go before a click's touch.
        wheel.interrupt()
        if keymap?.mouse(.left, down: true) == true { return }
        // The bars beside a frame that does not fill the window move it
        // (DisplaySizing.movesWindow); only the picture is Android's.
        movingWindow = DisplaySizing.movesWindow(at: convert(event.locationInWindow, from: nil), picture: displayRect)
        if movingWindow {
            window?.performDrag(with: event)
            return
        }
        let p = displayPoint(event.locationInWindow)
        lastClickInDisplay = CGPoint(x: p.x / displaySize.width, y: p.y / displaySize.height)
        sendTouches(pointer.mouseDown(x: p.x, y: p.y))
    }

    override func mouseDragged(with event: NSEvent) {
        if keymap?.isPointerLocked == true {
            keymap?.lockedMotion(dx: event.deltaX, dy: event.deltaY)
            return
        }
        if movingWindow { return }
        let p = displayPoint(event.locationInWindow)
        sendTouches(pointer.mouseDragged(x: p.x, y: p.y))
    }

    // Aiming with a button held: the locked mouse's motion (KeymapController).
    override func rightMouseDragged(with event: NSEvent) {
        if keymap?.isPointerLocked == true { keymap?.lockedMotion(dx: event.deltaX, dy: event.deltaY) } else { super.rightMouseDragged(with: event) }
    }

    override func otherMouseDragged(with event: NSEvent) {
        if keymap?.isPointerLocked == true { keymap?.lockedMotion(dx: event.deltaX, dy: event.deltaY) } else { super.otherMouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if keymap?.mouse(.left, down: false) == true { return }
        if movingWindow {
            movingWindow = false
            return
        }
        let p = displayPoint(event.locationInWindow)
        sendTouches(pointer.mouseUp(x: p.x, y: p.y))
    }

    override func rightMouseDown(with event: NSEvent) { _ = keymap?.mouse(.right, down: true) }
    override func rightMouseUp(with event: NSEvent) { _ = keymap?.mouse(.right, down: false) }

    override func otherMouseDown(with event: NSEvent) {
        if let button = MouseButton(buttonNumber: event.buttonNumber) { _ = keymap?.mouse(button, down: true) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if let button = MouseButton(buttonNumber: event.buttonNumber) { _ = keymap?.mouse(button, down: false) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        // Hover is not a touch. A held anchor tap follows it (KeymapController);
        // pointer-locked aiming uses raw GCMouse deltas instead, and these
        // only for a mouse GameController does not see.
        if keymap?.isPointerLocked == true {
            keymap?.lockedMotion(dx: event.deltaX, dy: event.deltaY)
            return
        }
        let rect = displayRect
        guard let keymap, rect.width > 0, rect.height > 0 else { return }
        // Per axis: a stretched picture (up to 2%) scales each axis its own way.
        _ = keymap.pointerMoved(dx: event.deltaX * displaySize.width / rect.width, dy: event.deltaY * displaySize.height / rect.height)
    }

    // MARK: Trackpad and wheel

    override func scrollWheel(with event: NSEvent) {
        // Scrolling over a window in the background (macOS sends it to the
        // window under the pointer) is the app's, not its key mapping's.
        if window?.isKeyWindow == true, keymap?.scroll(event) == true { return }
        let p = displayPoint(event.locationInWindow)
        // The mouse wheel, and in Mouse Wheel mode the trackpad too, by the
        // scroll mode (WheelScrolling.swift).
        if wheel.handle(event, at: p, touchesBusy: pointer.isActive) { return }
        if event.hasPreciseScrollingDeltas {
            // Momentum events are dropped: Android flings on its own after the finger lifts.
            guard event.momentumPhase.isEmpty else { return }
            let rect = displayRect
            let dx = event.scrollingDeltaX * displaySize.width / max(rect.width, 1)
            let dy = event.scrollingDeltaY * displaySize.height / max(rect.height, 1)
            if event.phase.contains(.began) {
                wheel.interrupt()
                sendTouches(pointer.scroll(phase: .began, x: p.x, y: p.y, dx: dx, dy: dy))
            } else if event.phase.contains(.changed) {
                sendTouches(pointer.scroll(phase: .changed, x: p.x, y: p.y, dx: dx, dy: dy))
            } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                sendTouches(pointer.scroll(phase: .ended, x: p.x, y: p.y, dx: 0, dy: 0))
            }
        }
    }

    override func magnify(with event: NSEvent) {
        let p = displayPoint(event.locationInWindow)
        if event.phase.contains(.began) {
            pinchTotal = 0
            wheel.interrupt()
            sendTouches(pointer.pinch(phase: .began, centerX: p.x, centerY: p.y, magnification: 0))
        }
        pinchTotal += event.magnification
        if event.phase.contains(.changed) {
            sendTouches(pointer.pinch(phase: .changed, centerX: p.x, centerY: p.y, magnification: pinchTotal))
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            sendTouches(pointer.pinch(phase: .ended, centerX: p.x, centerY: p.y, magnification: pinchTotal))
        }
    }

    /// Spec §1: a two-finger swipe to the left is Back. AppKit reports deltaX
    /// > 0 when the fingers move left ("Swipe between pages" must be on).
    override func swipe(with event: NSEvent) {
        if event.deltaX > 0 { sendBack() }
    }

    func sendBack() {
        let back = KeyboardMapping.androidBack
        send?(.key(KeyEvent(displayID: displayID, action: .down, keyCode: back)))
        send?(.key(KeyEvent(displayID: displayID, action: .up, keyCode: back)))
    }

    // MARK: Keyboard

    /// When macOS handles composition, these keys still go to Android as key events.
    private static let functionalKeyCodes = Set([
        KeyName.returnKey, .tab, .delete, .forwardDelete, .escape, .up, .down, .left, .right,
        .home, .end, .pageUp, .pageDown, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12,
    ].compactMap { KeyboardMapping.androidKeyCode(for: $0) } + [PhysicalKeyMapping.keypadEnter])

    /// Keep edits and the keys that change an editor's contents or selection in order.
    private static let editorKeyCodes = Set([
        KeyName.left, .right, .up, .down, .home, .end, .pageUp, .pageDown,
        .delete, .forwardDelete, .returnKey, .tab, .a, .c, .v, .x, .y, .z,
    ].compactMap { KeyboardMapping.androidKeyCode(for: $0) } + [PhysicalKeyMapping.keypadEnter])

    private static let commandPunctuation: [String: KeyName] = [
        " ": .space, "-": .minus, "_": .minus, "=": .equal, "+": .equal,
        "[": .leftBracket, "{": .leftBracket, "]": .rightBracket, "}": .rightBracket,
        "\\": .backslash, "|": .backslash, ";": .semicolon, ":": .semicolon,
        "'": .quote, "\"": .quote, ",": .comma, "<": .comma, ".": .period, ">": .period,
        "/": .slash, "?": .slash, "`": .grave, "~": .grave,
    ]

    /// Command can select its own layout (Dvorak–QWERTY ⌘, for example).
    /// Preserve the key position for navigation and keys without an Android character equivalent.
    private func commandKey(for event: NSEvent) -> KeyName? {
        if let text = event.characters, text.utf8.count == 1,
           let key = KeyName(rawValue: text.uppercased()) ?? Self.commandPunctuation[text] { return key }
        return KeyboardMapping.key(forMacKeyCode: event.keyCode)
    }

    /// The Android presses for a Mac shortcut in this event (⌘C, ⌥←, ⌘⌫, …).
    private func shortcut(_ key: KeyName, _ flags: NSEvent.ModifierFlags) -> [MacShortcuts.Press]? {
        MacShortcuts.presses(for: key, command: flags.contains(.command), option: flags.contains(.option),
                             shift: flags.contains(.shift), control: flags.contains(.control))
    }

    @discardableResult
    private func sendShortcut(_ key: KeyName, flags: NSEvent.ModifierFlags = .command) -> Bool {
        guard let presses = shortcut(key, flags) else { return false }
        if queueInputWhileAttaching({ $0.sendShortcut(key, flags: flags) }) { return true }
        let keepsComposition = key == .c || (key == .x && selectedRange().length == 0)
        if usesStockInputRouting, hasMarkedText(), !keepsComposition {
            // Paste follows the marked text even when the input method has selected a candidate.
            // Other editing commands, including Cut, operate on the current selection.
            if key == .v, let marked { sendEditorAction(.commit, text: marked.string) }
            else { sendEditorAction(.finish) }
            resetMacComposition()
        }
        for press in presses {
            tapKey(press.keyCode, meta: press.metaState)
        }
        return true
    }

    func inputEditorChanged(_ state: AvoInputEditorState?) {
        if let state, state.awaitingAttachment == true {
            guard attachingEditor?.session != state.session else { return }
            attachingEditor = AttachingEditor(session: state.session)
            macKeysDown.removeAll()
            updateEditor(nil)
            return
        }
        let pendingInput = attachingEditor?.session == state?.session ? attachingEditor?.pendingInput : nil
        attachingEditor = nil
        updateEditor(state)
        for handle in pendingInput ?? [] { handle(self) }
    }

    /// AppKit needs the new field's actual selection before interpreting its first key.
    private func queueInputWhileAttaching(_ handle: @escaping (DisplayView) -> Void) -> Bool {
        guard attachingEditor != nil else { return false }
        attachingEditor?.pendingInput.append(handle)
        return true
    }

    private func updateEditor(_ state: AvoInputEditorState?) {
        let previous = editor.state
        editor.update(state)
        if previous?.cursorAnchor != editor.state?.cursorAnchor { inputContext?.invalidateCharacterCoordinates() }
        let changedEditor = !usesStockInputRouting || previous?.session != editor.state?.session
        if changedEditor { macKeysDown.removeAll() }
        let lostMark = previous?.markSequence != nil && previous?.markSequence != editor.state?.markSequence
        if changedEditor || previous?.generation != editor.state?.generation || lostMark && marked != nil {
            resetMacComposition()
        }
        usesStockInputRouting = true
    }

    private func resetMacComposition() {
        discardingMarkedText = true
        marked = nil
        inputContext?.discardMarkedText()
        discardingMarkedText = false
    }

    private func sendEditorAction(_ action: AvoInputEdit.Action, text: String? = nil,
                                  caret: NSRange? = nil, replacement: NSRange? = nil) {
        guard !discardingMarkedText,
              let edit = editor.edit(action, text: text, selection: caret, replacement: replacement) else { return }
        sendEdit?(edit)
    }

    private func keyDown(_ event: NSEvent, code: UInt32, scan: UInt32 = 0) {
        guard event.type != .keyDown || !event.isARepeat else { return }
        macKeysDown.remove(event.keyCode)
        let key = routedKey(code, scan: scan)
        keysDown[event.keyCode] = key
        sendKey(key, down: true, meta: meta(event.modifierFlags))
    }

    override func keyDown(with event: NSEvent) {
        if !event.isARepeat || attachingEditor?.keysDown.contains(event.keyCode) == true,
           queueInputWhileAttaching({ $0.keyDown(with: event) }) {
            attachingEditor?.keysDown.insert(event.keyCode)
            return
        }
        let key = KeyboardMapping.key(forMacKeyCode: event.keyCode)
        let flags = event.modifierFlags
        if event.isARepeat {
            if var held = keysDown[event.keyCode] {
                held.repeats += 1
                keysDown[event.keyCode] = held
                sendKey(held, down: true, meta: meta(flags))
                return
            }
            guard macKeysDown.contains(event.keyCode) else {
                if let key { _ = keymap?.key(key, down: true, isRepeat: true) }
                return
            }
        } else {
            if let key, keymap?.key(key, down: true, isRepeat: false) == true { return }
            macKeysDown.insert(event.keyCode)
        }
        if key == .escape && (!usesStockInputRouting || !hasMarkedText()) {
            if !event.isARepeat { sendBack() }
            return
        }
        let forwardsShortcut = (usesStockInputRouting && flags.contains(.command)) || (!forwardsPhysicalKeys && !hasMarkedText())
        if forwardsShortcut, let shortcutKey = flags.contains(.command) ? commandKey(for: event) : key,
           sendShortcut(shortcutKey, flags: flags) { return }
        // Any other ⌘ combination belongs to the window (or to nothing).
        if flags.contains(.command) { return }
        let extraKey = PhysicalKeyMapping.extraMacKeys[event.keyCode]
        let code = extraKey?.code ?? KeyboardMapping.androidKeyCode(forMacKeyCode: event.keyCode)
        if forwardsPhysicalKeys {
            if let code, let scan = extraKey?.scan ?? PhysicalKeyMapping.evdevCodes[code] {
                keyDown(event, code: code, scan: UInt32(scan))
            }
            return
        }
        // While an input method is composing, every key belongs to it.
        if let code, !hasMarkedText(), Self.functionalKeyCodes.contains(code) || (key != nil && flags.contains(.control)) {
            keyDown(event, code: code)
            return
        }
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        if attachingEditor?.keysDown.remove(event.keyCode) != nil,
           queueInputWhileAttaching({ $0.keyUp(with: event) }) { return }
        macKeysDown.remove(event.keyCode)
        if let key = KeyboardMapping.key(forMacKeyCode: event.keyCode) {
            _ = keymap?.key(key, down: false, isRepeat: false)
        }
        if let sent = keysDown.removeValue(forKey: event.keyCode) {
            sendKey(sent, down: false, meta: meta(event.modifierFlags))
        }
    }

    override func flagsChanged(with event: NSEvent) {
        // Modifiers can be keymap triggers (Shift to sprint, Option to toggle the cursor).
        guard let key = KeyboardMapping.key(forMacKeyCode: event.keyCode) else { return }
        // Read from the event: counting the changes went backwards once another window took one
        // (⇧⌘K: Shift down here, up in the editor), and Shift to run walked while held.
        let down = KeyboardMapping.isModifierDown(key, flags: event.modifierFlags.rawValue)
        let mapped = keymap?.key(key, down: down, isRepeat: false) == true
        if !down, let sent = keysDown.removeValue(forKey: event.keyCode) {
            sendKey(sent, down: false, meta: meta(event.modifierFlags))
            return
        }
        guard !mapped else { return }
        if key == .capsLock, forwardsPhysicalKeys {
            tapKey(115, meta: meta(event.modifierFlags), scan: 58)
        } else if forwardsPhysicalKeys, key != .command && key != .rightCommand,
                  let code = KeyboardMapping.androidKeyCode(for: key), let scan = PhysicalKeyMapping.evdevCodes[code] {
            if down { keyDown(event, code: code, scan: UInt32(scan)) }
            else { sendKey(routedKey(code, scan: UInt32(scan)), down: false, meta: meta(event.modifierFlags)) }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘ shortcuts with an Android meaning reach Android when this view has
        // focus; the window's own (⌘W, ⌘Q, ⌘G, …) go to the menu.
        if window?.firstResponder === self, event.modifierFlags.contains(.command),
           let key = commandKey(for: event), shortcut(key, event.modifierFlags) != nil {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Edit menu

    @objc func undo(_ sender: Any?) { sendShortcut(.z) }
    @objc func redo(_ sender: Any?) { sendShortcut(.z, flags: [.command, .shift]) }
    @objc func cut(_ sender: Any?) { sendShortcut(.x) }
    @objc func copy(_ sender: Any?) { sendShortcut(.c) }
    @objc func paste(_ sender: Any?) { sendShortcut(.v) }
    @objc override func selectAll(_ sender: Any?) { sendShortcut(.a) }
    @objc func performFindPanelAction(_ sender: Any?) { sendShortcut(.f) }

    private func routedKey(_ code: UInt32, scan: UInt32) -> HeldKey {
        let usesEditor = scan == 0 && sendEdit != nil && Self.editorKeyCodes.contains(code)
        return HeldKey(code: code, scan: scan, editorSession: usesEditor ? editor.state?.session : nil)
    }

    private func tapKey(_ code: UInt32, meta: UInt32, scan: UInt32 = 0) {
        let key = routedKey(code, scan: scan)
        // A Mac shortcut names an Android key even when another IME uses a different physical layout.
        if usesStockInputRouting, scan == 0, key.editorSession == nil, let sendKeyShortcut {
            sendKeyShortcut(code, meta)
            return
        }
        sendKey(key, down: true, meta: meta)
        sendKey(key, down: false, meta: meta)
    }

    private func sendKey(_ key: HeldKey, down: Bool, meta: UInt32) {
        let repeats = down ? key.repeats : 0
        if let session = key.editorSession {
            guard editor.state?.session == session, let sendEdit,
                  let edit = editor.key(key.code, down: down, meta: meta, repeatCount: repeats) else { return }
            sendEdit(edit)
        } else {
            send?(.key(KeyEvent(displayID: displayID, action: down ? .down : .up, keyCode: key.code,
                                metaState: meta, repeatCount: repeats, scanCode: key.scan)))
        }
    }

    private func meta(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value = KeyboardMapping.androidMetaState(shift: flags.contains(.shift), control: flags.contains(.control),
                                                      option: flags.contains(.option), command: false,
                                                      capsLock: flags.contains(.capsLock))
        if usesStockInputRouting && flags.rawValue & 0x207f != 0 {
            // Android layouts can assign a different character to right Option (AltGr).
            // Events without NX device-side bits use the ordinary left modifier.
            for (left, right, l, r): (KeyName, KeyName, UInt32, UInt32) in [
                (.shift, .rightShift, 0x40, 0x80), (.option, .rightOption, 0x10, 0x20),
                (.control, .rightControl, 0x2000, 0x4000),
            ] {
                if KeyboardMapping.isModifierDown(right, flags: flags.rawValue) {
                    value |= r
                    if !KeyboardMapping.isModifierDown(left, flags: flags.rawValue) { value &= ~l }
                }
            }
        }
        return value
    }

    // MARK: NSTextInputClient (typing, dead keys, IME, emoji)

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard !discardingMarkedText else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if queueInputWhileAttaching({ $0.insertText(text, replacementRange: replacementRange) }) { return }
        marked = nil
        if usesStockInputRouting {
            sendEditorAction(.commit, text: text, replacement: replacementRange)
            return
        }
        guard !text.isEmpty else { return }
        // Split long input into records the Input channel accepts.
        var chunk = ""
        for character in text {
            if (chunk + String(character)).utf8.count > InputWire.maxTextBytes {
                send?(.text(displayID: displayID, chunk))
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { send?(.text(displayID: displayID, chunk)) }
    }

    override func doCommand(by selector: Selector) {
        guard !discardingMarkedText else { return }
        if queueInputWhileAttaching({ $0.doCommand(by: selector) }) { return }
        if usesStockInputRouting, selector == #selector(NSResponder.cancelOperation(_:)), hasMarkedText() {
            sendEditorAction(.cancel)
            marked = nil
        }
        // Editing commands (Return, Delete, arrows) are sent as key events in keyDown;
        // anything else the input method asks for has no Android equivalent.
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !discardingMarkedText else { return }
        if queueInputWhileAttaching({ $0.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }) { return }
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
        sendEditorAction(.mark, text: marked?.string ?? "", caret: selectedRange, replacement: replacementRange)
        if marked?.length == 0 { marked = nil }
    }

    func unmarkText() {
        guard !discardingMarkedText else { return }
        if queueInputWhileAttaching({ $0.unmarkText() }) { return }
        if usesStockInputRouting && hasMarkedText() { sendEditorAction(.finish) }
        marked = nil
    }
    func selectedRange() -> NSRange { editor.selection ?? NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange {
        if !usesStockInputRouting, let marked { return NSRange(location: 0, length: marked.length) }
        return editor.marked ?? NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { marked != nil || editor.marked != nil }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let (text, shared) = editor.substring(range) else { return nil }
        actualRange?.pointee = shared
        return NSAttributedString(string: text)
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let picture = displayRect
        if let anchor = editor.state?.cursorAnchor, displaySize.width > 0, displaySize.height > 0 {
            let sx = picture.width / displaySize.width, sy = picture.height / displaySize.height
            let r = anchor.rect
            let rect = NSRect(x: picture.minX + CGFloat(r.x) * sx,
                              y: picture.maxY - (CGFloat(r.y) + CGFloat(r.height)) * sy,
                              width: CGFloat(r.width) * sx, height: CGFloat(r.height) * sy)
                .intersection(picture)
            // A visible insertion point has zero width, even at the right edge of the picture.
            if !rect.isNull && (rect.height > 0 || rect.width > 0) {
                actualRange?.pointee = NSRange(location: anchor.index, length: 0)
                return window.convertToScreen(convert(rect, to: nil))
            }
        }
        // Some Android editors omit cursor geometry. The click that focused the field is
        // still a better location for candidates when the pointer has since moved away.
        let point = lastClickInDisplay.map {
            NSPoint(x: picture.minX + $0.x * picture.width, y: picture.maxY - $0.y * picture.height)
        } ?? convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let height = min(16, picture.height)
        let rect = NSRect(x: max(picture.minX, min(point.x, picture.maxX - 1)),
                          y: max(picture.minY, min(point.y - height / 2, picture.maxY - height)), width: 1, height: height)
        actualRange?.pointee = NSRange(location: range.location, length: 0)
        return window.convertToScreen(convert(rect, to: nil))
    }
}
