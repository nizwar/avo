import AppKit
import AvoKeymap
import AvoKit
import AvoProtocol
import GameController

/// The native keyboard and mouse of one window (Game Controls ▸ Native
/// Keyboard and Mouse), for apps that support both themselves: Android gets
/// every key as it is pressed, and a click captures the Mac's mouse as
/// Android's own (NativeInput, HostAgent's EngineMouse). ⌥ frees it. The key
/// mapping's Game Mode, which turns keys and clicks into touches, is the
/// other way to play: turning one on turns the other off.
@MainActor
final class NativeInputController {
    /// Remembered per app, in the App Shim's defaults, like Game Mode. The
    /// Control Panel's Game Mode setting turns it off there (ShimPreferences).
    private static let key = "AvoNativeInput"

    private weak var view: DisplayView?
    private let send: (InputRecord) -> Void
    private var input: NativeInput
    private let defaults: UserDefaults
    /// Short messages for the window (the mouse captured or free).
    var onNotice: ((String) -> Void)?
    /// It was turned on or off.
    var onChange: ((Bool) -> Void)?

    private(set) var isOn: Bool
    /// The Mac's mouse is the app's now, its pointer hidden.
    var isCaptured: Bool { input.isCaptured }

    /// Movement not sent yet: one record covers what came in one turn of the main thread.
    private var pending = (dx: 0.0, dy: 0.0)
    private var flushScheduled = false
    /// GameController's mice, while captured: their raw movement.
    private var mouseObservers: [any NSObjectProtocol] = []
    private var rawMotionAt: CFTimeInterval = 0
    /// In this capture the mouse moved without raw movement: its events count.
    private var eventMotionOnly = false
    /// Movement from events, kept until raw movement would have come.
    private var heldMotion: (dx: Double, dy: Double)?
    private var captureNumber = 0

    init(displayID: UInt32, view: DisplayView, defaults: UserDefaults = .standard, send: @escaping (InputRecord) -> Void) {
        self.view = view
        self.send = send
        self.defaults = defaults
        input = NativeInput(displayID: displayID)
        isOn = defaults.bool(forKey: Self.key)
    }

    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        defaults.set(on, forKey: Self.key)
        // Nothing the other way of input pressed stays down, and the reverse.
        view?.releaseAll()
        onChange?(on)
        onNotice?(on ? String(localized: "Native keyboard and mouse is on. Click the app to use the mouse in it; ⌥ frees it.", bundle: .windowHost)
                     : String(localized: "Native keyboard and mouse is off: typing and clicks work as usual.", bundle: .windowHost))
    }

    /// The window's input is the app's as it is: not while the key mapping
    /// editor is open over it.
    private var active: Bool { isOn && view?.keymap?.isEditing != true }

    private func emit(_ records: [InputRecord]) {
        for record in records { send(record) }
    }

    /// Focus left the window, or the mode went off: every key and button up, the mouse free.
    func releaseAll() {
        emit(input.releaseKeys())
        free()
    }

    // MARK: Keyboard (true: the event is dealt with)

    func keyDown(_ event: NSEvent) -> Bool {
        // ⌘ shortcuts stay the Mac's, and the ones Android knows (⌘C, ⌘V) work as ever.
        guard active, !event.modifierFlags.contains(.command) else { return false }
        if event.isARepeat { return true }
        releaseUnseen()
        emit(input.key(event.keyCode, down: true))
        return true
    }

    func keyUp(_ event: NSEvent) -> Bool {
        // Also a key that went down before the mode changed or ⌘ was pressed.
        let records = input.key(event.keyCode, down: false)
        emit(records)
        return active || !records.isEmpty
    }

    func flagsChanged(_ event: NSEvent) -> Bool {
        guard active, let key = KeyboardMapping.key(forMacKeyCode: event.keyCode) else { return false }
        let down = KeyboardMapping.isModifierDown(key, flags: event.modifierFlags.rawValue)
        switch key {
        case .option, .rightOption:
            if down { input.isCaptured ? free(telling: true) : capture() }
        case .command, .rightCommand:
            // macOS keeps the keyUp of a key that comes up while ⌘ is held.
            if down { emit(input.releaseKeys()) }
        case .capsLock:
            // One event per press: on, then off. Android toggles on the press.
            emit(input.key(event.keyCode, down: true) + input.key(event.keyCode, down: false))
        default:
            emit(input.key(event.keyCode, down: down))
        }
        return true
    }

    /// Keys whose keyUp went elsewhere (Mission Control, a menu) come up at the next press.
    private func releaseUnseen() {
        for code in input.heldKeys where !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code)) {
            emit(input.key(code, down: false))
        }
    }

    // MARK: Mouse (true: the event is dealt with)

    /// A button on the picture. While the mouse is free, the click captures
    /// it and does nothing else.
    func button(_ number: Int, down: Bool) -> Bool {
        guard active else { return false }
        if input.isCaptured {
            // The movement before the click comes before it.
            flush()
            emit(input.button(number, down: down))
        } else if down {
            capture()
        }
        return true
    }

    /// The window's mouse events: movement of a mouse GameController does
    /// not see (some wireless receivers), held a moment to be sure.
    func moved(_ event: NSEvent) -> Bool {
        guard active else { return false }
        guard input.isCaptured, event.deltaX != 0 || event.deltaY != 0, CACurrentMediaTime() - rawMotionAt >= 0.5 else { return true }
        if eventMotionOnly {
            move(dx: event.deltaX, dy: event.deltaY)
        } else if let held = heldMotion {
            heldMotion = (held.dx + event.deltaX, held.dy + event.deltaY)
        } else {
            heldMotion = (event.deltaX, event.deltaY)
            let capture = captureNumber
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, capture == self.captureNumber, self.input.isCaptured, let held = self.heldMotion else { return }
                    self.heldMotion = nil
                    self.eventMotionOnly = true
                    self.move(dx: held.dx, dy: held.dy)
                }
            }
        }
        return true
    }

    func scroll(_ event: NSEvent) -> Bool {
        guard active else { return false }
        // What the trackpad does after the fingers lift is Android's to add.
        guard event.momentumPhase.isEmpty else { return true }
        let precise = event.hasPreciseScrollingDeltas
        let lines = WheelNotch.lines(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                     shift: !precise && event.modifierFlags.contains(.shift))
        emit(input.scroll(dx: lines.dx, dy: lines.dy, precise: precise))
        return true
    }

    /// Pinches have no meaning for a mouse.
    var takesGestures: Bool { active }

    private func move(dx: Double, dy: Double) {
        pending.dx += dx
        pending.dy += dy
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        let (dx, dy) = pending
        pending = (0, 0)
        emit(input.move(dx: dx, dy: dy))
    }

    // MARK: Capture

    private func capture() {
        guard !input.isCaptured, let view, let window = view.window, window.isKeyWindow else { return }
        captureNumber += 1
        pending = (0, 0)
        heldMotion = nil
        eventMotionOnly = false
        rawMotionAt = 0
        emit(input.capture())
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        // The hidden pointer waits over the picture, so clicks keep landing here.
        let rect = view.displayRect
        let center = window.convertPoint(toScreen: view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil))
        if let main = NSScreen.screens.first {
            CGWarpMouseCursorPosition(CGPoint(x: center.x, y: main.frame.maxY - center.y))
        }
        listenToMice()
        onNotice?(String(localized: "The mouse is in the app. Press ⌥ to free it.", bundle: .windowHost))
    }

    private func free(telling: Bool = false) {
        guard input.isCaptured else { return }
        flush()
        emit(input.release())
        captureNumber += 1
        for mouse in GCMouse.mice() { mouse.mouseInput?.mouseMovedHandler = nil }
        for observer in mouseObservers { NotificationCenter.default.removeObserver(observer) }
        mouseObservers = []
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        if telling { onNotice?(String(localized: "Mouse free. Click the app to use it there again.", bundle: .windowHost)) }
    }

    /// Raw movement, without the Mac's pointer speed: from every mouse
    /// GameController sees, also one connected meanwhile.
    private func listenToMice() {
        for mouse in GCMouse.mice() { listen(to: mouse) }
        mouseObservers = [Notification.Name.GCMouseDidConnect, .GCMouseDidBecomeCurrent].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.input.isCaptured else { return }
                    for mouse in GCMouse.mice() { self.listen(to: mouse) }
                }
            }
        }
    }

    private func listen(to mouse: GCMouse) {
        mouse.mouseInput?.mouseMovedHandler = { [weak self] _, dx, dy in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rawMotionAt = CACurrentMediaTime()
                // The window's events said the same movement.
                self.heldMotion = nil
                self.eventMotionOnly = false
                self.move(dx: Double(dx), dy: Double(-dy))
            }
        }
    }
}
