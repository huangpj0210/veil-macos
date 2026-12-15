import Foundation
import VeilClientRuntime

/// Precise trackpads report points, detented wheels report lines. Preserve
/// fractional motion between events, never between owners or gestures.
struct TerminalWheel {
    enum Mode { case history, mouse, arrows }
    private var owner: Mode?
    private var remainder: CGFloat = 0

    mutating func consume(delta: CGFloat, precise: Bool, lineHeight: CGFloat, mode: Mode, began: Bool = false) -> Int {
        if began || owner != mode || !precise { remainder = 0 }
        owner = mode
        guard delta.isFinite, delta != 0 else { return 0 }
        if !precise {
            let lines = max(1, Int(min(1000, abs(delta).rounded())))
            return delta > 0 ? lines : -lines
        }
        let height = max(1, lineHeight)
        remainder += delta
        let steps = Int(max(-1000, min(1000, remainder / height)))
        remainder.formTruncatingRemainder(dividingBy: height)
        return steps
    }
}

/// Decide who owns a gesture at mouse-down. Changing Option while dragging
/// must not give the application a release without a matching press.
struct TerminalPointer {
    private struct Motion: Equatable {
        let button: Int
        let col: Int
        let row: Int
        let modifiers: TerminalKeyModifiers
    }

    var wheel = TerminalWheel()
    private var captured: Set<Int> = []
    private var lastMotion: Motion?

    mutating func press(button: Int, col: Int, row: Int, modifiers: TerminalKeyModifiers, session: TerminalSession) -> Bool {
        lastMotion = nil
        captured.remove(button)
        guard !modifiers.contains(.option), session.withEmulator({ $0.mouseMode != .none }) else { return false }
        captured.insert(button)
        session.sendMouse(button: button, col: col, row: row, pressed: true, modifiers: modifiers)
        return true
    }

    mutating func release(button: Int, col: Int, row: Int, modifiers: TerminalKeyModifiers, session: TerminalSession) {
        lastMotion = nil
        guard captured.remove(button) != nil else { return }
        session.sendMouse(button: button, col: col, row: row, pressed: false, modifiers: modifiers)
    }

    mutating func drag(button: Int, col: Int, row: Int, modifiers: TerminalKeyModifiers, session: TerminalSession) -> Bool {
        guard captured.contains(button) else { return false }
        move(button: button, col: col, row: row, modifiers: modifiers, session: session)
        return true
    }

    mutating func hover(col: Int, row: Int, modifiers: TerminalKeyModifiers, session: TerminalSession) {
        guard !modifiers.contains(.option), session.withEmulator({ $0.mouseMode == .anyEvent }) else {
            lastMotion = nil
            return
        }
        move(button: 3, col: col, row: row, modifiers: modifiers, session: session)
    }

    private mutating func move(button: Int, col: Int, row: Int, modifiers: TerminalKeyModifiers, session: TerminalSession) {
        let motion = Motion(button: button, col: col, row: row, modifiers: modifiers)
        guard motion != lastMotion else { return }
        lastMotion = motion
        session.sendMouse(button: button, col: col, row: row, pressed: true, motion: true, modifiers: modifiers)
    }
}
