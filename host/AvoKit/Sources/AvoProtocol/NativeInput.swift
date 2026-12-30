import AvoInput
import Foundation

/// A window's keyboard and mouse as they are, for apps that support both
/// themselves (Android sees a hardware keyboard and a mouse): keys stay down
/// until they come up instead of typing, and while the window has the Mac's
/// mouse captured, its movement, buttons and wheel are Android's mouse. The
/// Window Host's NativeInputController feeds it; HostAgent plays its records
/// (docs/protocol.md, KEY with a scan code and MOUSE).
public struct NativeInput: Sendable {
    public var displayID: UInt32
    /// The Mac's mouse is Android's now.
    public private(set) var isCaptured = false
    /// The Mac key codes held down.
    public private(set) var heldKeys: Set<UInt16> = []
    /// MotionEvent.BUTTON_* bits, which are in the order of NSEvent's button numbers.
    private var buttons: UInt32 = 0
    /// Where the mouse is, in its own counts from where the capture began.
    /// It runs on without the display's edges, so only whole counts are sent
    /// and no fraction is lost.
    private var x = 0.0, y = 0.0
    private var sentX = 0.0, sentY = 0.0
    /// Trackpad points and wheel fractions that are no notch yet.
    private var rest = (x: 0.0, y: 0.0)

    /// The points of trackpad scrolling that make one wheel notch.
    public static let trackpadNotch = 40.0
    /// Further from its start than this the position starts at 0 again: it
    /// travels as a 32-bit float, which counts exactly only up to 2^24.
    static let longestWay = 1_000_000.0

    public init(displayID: UInt32) {
        self.displayID = displayID
    }

    // MARK: Keyboard

    /// Nothing for a key Linux has no code for, and for one that is down (or up) already.
    public mutating func key(_ macKeyCode: UInt16, down: Bool) -> [InputRecord] {
        guard let code = Self.linuxCode(forMacKeyCode: macKeyCode),
              down ? heldKeys.insert(macKeyCode).inserted : heldKeys.remove(macKeyCode) != nil else { return [] }
        return [.key(KeyEvent(displayID: displayID, action: down ? .down : .up, keyCode: 0, scanCode: UInt32(code)))]
    }

    public mutating func releaseKeys() -> [InputRecord] {
        heldKeys.sorted().flatMap { key($0, down: false) }
    }

    // MARK: Mouse

    public mutating func capture() -> [InputRecord] {
        guard !isCaptured else { return [] }
        isCaptured = true
        buttons = 0
        rest = (0, 0)
        return [begin()]
    }

    /// The capture ends: every button up. Android keeps the mouse, still.
    public mutating func release() -> [InputRecord] {
        guard isCaptured else { return [] }
        isCaptured = false
        buttons = 0
        return [mouse(.hoverExit)]
    }

    /// A button by its NSEvent number (0 left, 1 right, 2 middle, 3 back, 4 forward).
    public mutating func button(_ number: Int, down: Bool) -> [InputRecord] {
        guard isCaptured, (0..<5).contains(number) else { return [] }
        let bit = UInt32(1) << UInt32(number)
        guard (buttons & bit != 0) != down else { return [] }
        buttons ^= bit
        return [mouse(down ? .buttonPress : .buttonRelease, button: bit)]
    }

    /// Movement in counts, y down.
    public mutating func move(dx: Double, dy: Double) -> [InputRecord] {
        guard isCaptured, dx.isFinite, dy.isFinite else { return [] }
        x += dx
        y += dy
        guard x.rounded() != sentX || y.rounded() != sentY else { return [] }
        let moved = mouse(.hoverMove)
        guard max(abs(sentX), abs(sentY)) > Self.longestWay else { return [moved] }
        return [moved, begin()]
    }

    /// Scrolling, positive up and to the left as in NSEvent: lines of a
    /// wheel, or points of a trackpad (`precise`), which add up to notches.
    public mutating func scroll(dx: Double, dy: Double, precise: Bool) -> [InputRecord] {
        guard isCaptured, dx.isFinite, dy.isFinite else { return [] }
        // A wheel's first line may be a fraction (macOS accelerates it): still a notch.
        func steps(_ delta: Double, _ rest: inout Double) -> Double {
            guard precise else { return delta > 0 ? max(delta.rounded(), 1) : delta < 0 ? min(delta.rounded(), -1) : 0 }
            if rest != 0, (rest > 0) != (delta > 0), delta != 0 { rest = 0 }
            rest += delta
            let whole = (rest / Self.trackpadNotch).rounded(.towardZero)
            rest -= whole * Self.trackpadNotch
            return whole
        }
        let horizontal = steps(dx, &rest.x), vertical = steps(dy, &rest.y)
        guard horizontal != 0 || vertical != 0 else { return [] }
        // AXIS_HSCROLL is positive to the right.
        return [.scroll(ScrollEvent(displayID: displayID, x: Float(sentX), y: Float(sentY), horizontal: Float(-horizontal),
                                    vertical: Float(vertical), buttons: buttons))]
    }

    /// The position counts from 0 again; nothing moves.
    private mutating func begin() -> InputRecord {
        (x, y) = (x - x.rounded(), y - y.rounded())
        return mouse(.hoverEnter)
    }

    private mutating func mouse(_ action: MouseEvent.Action, button: UInt32 = 0) -> InputRecord {
        (sentX, sentY) = (x.rounded(), y.rounded())
        return .mouse(MouseEvent(displayID: displayID, action: action, x: Float(sentX), y: Float(sentY), buttons: buttons, actionButton: button))
    }

    // MARK: Key codes

    /// Linux's KEY_* code for a key of a Mac keyboard (kVK_*), by its place:
    /// games go by it, and Android's own layout makes the characters.
    public static func linuxCode(forMacKeyCode code: UInt16) -> UInt16? { linuxCodes[code] }

    private static let linuxCodes: [UInt16: UInt16] = [
        // A S D F H G Z X C V, ISO §, B Q W E R Y T
        0x00: 30, 0x01: 31, 0x02: 32, 0x03: 33, 0x04: 35, 0x05: 34, 0x06: 44, 0x07: 45, 0x08: 46, 0x09: 47,
        0x0A: 86, 0x0B: 48, 0x0C: 16, 0x0D: 17, 0x0E: 18, 0x0F: 19, 0x10: 21, 0x11: 20,
        // 1 2 3 4 6 5 = 9 7 - 8 0 ] O U [ I P
        0x12: 2, 0x13: 3, 0x14: 4, 0x15: 5, 0x16: 7, 0x17: 6, 0x18: 13, 0x19: 10, 0x1A: 8, 0x1B: 12, 0x1C: 9, 0x1D: 11,
        0x1E: 27, 0x1F: 24, 0x20: 22, 0x21: 26, 0x22: 23, 0x23: 25,
        // Return L J ' K ; \ , / N M . Tab Space ` Delete Esc
        0x24: 28, 0x25: 38, 0x26: 36, 0x27: 40, 0x28: 37, 0x29: 39, 0x2A: 43, 0x2B: 51, 0x2C: 53, 0x2D: 49, 0x2E: 50,
        0x2F: 52, 0x30: 15, 0x31: 57, 0x32: 41, 0x33: 14, 0x35: 1,
        // Right and left Command, Shift, Caps Lock, Option, Control, right Shift, right Option, right Control
        0x36: 126, 0x37: 125, 0x38: 42, 0x39: 58, 0x3A: 56, 0x3B: 29, 0x3C: 54, 0x3D: 100, 0x3E: 97,
        // Keypad: . * + Clear (Num Lock) / Enter - = 0…9
        0x41: 83, 0x43: 55, 0x45: 78, 0x47: 69, 0x4B: 98, 0x4C: 96, 0x4E: 74, 0x51: 117, 0x52: 82, 0x53: 79, 0x54: 80,
        0x55: 81, 0x56: 75, 0x57: 76, 0x58: 77, 0x59: 71, 0x5B: 72, 0x5C: 73,
        // JIS: Yen, underscore, keypad comma
        0x5D: 124, 0x5E: 89, 0x5F: 121,
        // F1…F12
        0x7A: 59, 0x78: 60, 0x63: 61, 0x76: 62, 0x60: 63, 0x61: 64, 0x62: 65, 0x64: 66, 0x65: 67, 0x6D: 68, 0x67: 87, 0x6F: 88,
        // Help (Insert), Home, Page Up, forward delete, End, Page Down, arrows left right down up
        0x72: 110, 0x73: 102, 0x74: 104, 0x75: 111, 0x77: 107, 0x79: 109, 0x7B: 105, 0x7C: 106, 0x7D: 108, 0x7E: 103,
    ]
}
