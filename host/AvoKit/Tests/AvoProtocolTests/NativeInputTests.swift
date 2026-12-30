import Testing
@testable import AvoProtocol

@Suite struct NativeInputTests {
    private func key(_ code: UInt32, _ action: KeyAction) -> InputRecord {
        .key(KeyEvent(displayID: 3, action: action, keyCode: 0, scanCode: code))
    }

    private func mouse(_ action: MouseEvent.Action, _ x: Float, _ y: Float, buttons: UInt32 = 0, button: UInt32 = 0) -> InputRecord {
        .mouse(MouseEvent(displayID: 3, action: action, x: x, y: y, buttons: buttons, actionButton: button))
    }

    @Test func aKeyIsDownUntilItComesUp() {
        var input = NativeInput(displayID: 3)
        #expect(input.key(0x0D, down: true) == [key(17, .down)], "W")
        #expect(input.key(0x0D, down: true).isEmpty, "a repeat")
        #expect(input.key(0x38, down: true) == [key(42, .down)], "Shift is a key like any other")
        #expect(input.key(0x0D, down: false) == [key(17, .up)])
        #expect(input.key(0x0D, down: false).isEmpty)
        #expect(input.key(0x3F, down: true).isEmpty, "Linux has no code for fn")
        #expect(input.releaseKeys() == [key(42, .up)])
        #expect(input.heldKeys.isEmpty)
    }

    @Test func theMouseCountsOnlyWhileCaptured() {
        var input = NativeInput(displayID: 3)
        #expect(input.move(dx: 5, dy: 5).isEmpty && input.button(0, down: true).isEmpty && input.scroll(dx: 0, dy: 1, precise: false).isEmpty)
        #expect(input.capture() == [mouse(.hoverEnter, 0, 0)])
        #expect(input.capture().isEmpty)
        #expect(input.move(dx: 12, dy: -7) == [mouse(.hoverMove, 12, -7)])
        #expect(input.button(1, down: true) == [mouse(.buttonPress, 12, -7, buttons: 2, button: 2)])
        #expect(input.button(1, down: true).isEmpty)
        #expect(input.move(dx: 1, dy: 0) == [mouse(.hoverMove, 13, -7, buttons: 2)])
        // Let go of the mouse with the button held: it is up.
        #expect(input.release() == [mouse(.hoverExit, 13, -7)])
        #expect(input.button(1, down: false).isEmpty && input.release().isEmpty)
        #expect(input.capture() == [mouse(.hoverEnter, 0, 0)])
    }

    @Test func slowMovementAddsUp() {
        var input = NativeInput(displayID: 3)
        _ = input.capture()
        let records = (0..<10).flatMap { _ in input.move(dx: 0.3, dy: -0.1) }
        guard case .mouse(let last)? = records.last else { Issue.record("nothing moved"); return }
        #expect(last.x == 3 && last.y == -1)
        #expect(records.count == 3, "only whole counts go out")
        #expect(input.move(dx: .nan, dy: 1).isEmpty)
    }

    /// The position is a 32-bit float: far out it starts at 0 again, and no count is lost.
    @Test func turningForeverStaysExact() {
        var input = NativeInput(displayID: 3)
        _ = input.capture()
        var at: Float = 0, moved = 0.0, starts = 0
        for _ in 0..<5_000 {
            for case .mouse(let event) in input.move(dx: 999, dy: 0) {
                if event.action == .hoverEnter { starts += 1 } else { moved += Double(event.x - at) }
                at = event.x
            }
        }
        #expect(moved == 5_000 * 999)
        #expect(starts == 4)
    }

    @Test func theWheelTurnsInNotchesAndTheTrackpadAddsUpToThem() {
        var input = NativeInput(displayID: 3)
        _ = input.capture()
        func scrolled(_ records: [InputRecord]) -> [[Float]] {
            records.map { if case .scroll(let event) = $0 { [event.horizontal, event.vertical] } else { [] } }
        }
        #expect(scrolled(input.scroll(dx: 0, dy: 0.1, precise: false)) == [[0, 1]], "one slow notch")
        #expect(scrolled(input.scroll(dx: 0, dy: -3, precise: false)) == [[0, -3]])
        #expect(input.scroll(dx: 0, dy: 30, precise: true).isEmpty)
        #expect(scrolled(input.scroll(dx: 0, dy: 60, precise: true)) == [[0, 2]])
        #expect(input.scroll(dx: 0, dy: -39, precise: true).isEmpty, "turned the other way: from nothing again")
        #expect(scrolled(input.scroll(dx: 40, dy: 0, precise: true)) == [[-1, 0]], "content to the right scrolls left")
        #expect(input.scroll(dx: 0, dy: 0, precise: false).isEmpty)
    }

    @Test func everyKeyHasACodeOfItsOwn() {
        let codes = (0...0x7F).compactMap { NativeInput.linuxCode(forMacKeyCode: $0) }
        #expect(codes.count == Set(codes).count)
        #expect(codes.allSatisfy { (1...248).contains($0) }, "the engine's keyboard has no others")
    }
}
