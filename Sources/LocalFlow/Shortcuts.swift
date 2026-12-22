import AppKit
import CoreMedia

enum Trigger: Int, CaseIterable, Identifiable, Codable {
    case fn = 63, dictation = 176
    case rightOption = 61, leftOption = 58, rightCommand = 54, leftCommand = 55
    case rightControl = 62, leftControl = 59, mouse4 = 1003, mouse5 = 1004

    var id: Self { self }

    var label: String {
        switch self {
        case .fn: "Fn"
        case .dictation: "F5 · Dictation"
        case .rightOption: "Right Option"
        case .leftOption: "Left Option"
        case .rightCommand: "Right Command"
        case .leftCommand: "Left Command"
        case .rightControl: "Right Control"
        case .leftControl: "Left Control"
        case .mouse4: "Mouse 4"
        case .mouse5: "Mouse 5"
        }
    }

    // Core Graphics includes the device-dependent, side-specific NX modifier bits.
    var flag: CGEventFlags {
        switch self {
        case .fn: .maskSecondaryFn
        case .rightOption: CGEventFlags(rawValue: 0x40)
        case .leftOption: CGEventFlags(rawValue: 0x20)
        case .rightCommand: CGEventFlags(rawValue: 0x10)
        case .leftCommand: CGEventFlags(rawValue: 0x08)
        case .rightControl: CGEventFlags(rawValue: 0x2000)
        case .leftControl: CGEventFlags(rawValue: 0x01)
        case .dictation, .mouse4, .mouse5: []
        }
    }
}

struct ShortcutGesture {
    enum Action { case toggle, finish, takeBack, waitForHold, beginHold, endHold, cancelHold, tap, cancel, reopen, paste }
    private enum State { case idle, tapping, pressed, pending, started, holding, reopening }
    private var state = State.idle

    /// With `reopens`, a tap of either key brings the last dictation back. With `starts`, a hands-free key that does
    /// nothing else starts on its way down, and the end of a `long` press finishes what it started.
    mutating func change(key: Int?, down: Bool, toggle: Trigger, hold: Trigger,
                         reopens: Bool = false, starts: Bool = false, long: Bool = false) -> Action? {
        let isDictationKey = key == toggle.rawValue || key == hold.rawValue
        if reopens, down, isDictationKey, state == .idle {
            state = .reopening
            return nil
        }
        if state == .reopening {
            // Shift can come up first.
            if key == 56 || key == 60 { return nil }
            state = .idle
            return isDictationKey && !down ? .reopen : nil
        }
        if down {
            if key == 53 {
                state = .idle
                return .cancel
            }
            let was = state, recording = was == .pressed || was == .started || was == .holding
            if recording, key == 1000 || key == 1001 { return nil }
            guard was == .idle else {
                state = .idle
                return was == .pressed ? .takeBack : recording ? .cancelHold : nil
            }
            if key == toggle.rawValue {
                // Fn and the modifiers go down for every shortcut, so they wait for the release.
                if starts, toggle.flag.isEmpty {
                    state = .pressed
                    return .toggle
                }
                state = .tapping
            } else if key == hold.rawValue {
                state = .pending
                return .waitForHold
            }
            return nil
        }

        if key == toggle.rawValue, state == .tapping || state == .pressed {
            defer { state = .idle }
            return state == .tapping ? .toggle : long ? .finish : nil
        }
        if key == hold.rawValue {
            let was = state
            state = .idle
            switch was {
            case .holding: return .endHold
            case .pending, .started: return .tap
            case .idle, .tapping, .pressed, .reopening: return nil
            }
        }
        return nil
    }

    /// Called when the hold key has stayed down long enough to record, and again when it has outlasted a tap.
    mutating func held() -> Action? {
        switch state {
        case .pending:
            state = .started
            return .beginHold
        case .started:
            state = .holding
            return nil
        case .idle, .tapping, .pressed, .holding, .reopening:
            return nil
        }
    }
}

@MainActor
final class ShortcutListener {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var gesture = ShortcutGesture()
    private var captured = Set<Int>()
    /// Whether keys can be kept from other apps.
    var filtering = false
    private var pending: Task<Void, Never>?
    /// Hands-free presses sent but not handled yet. One of them may be a start.
    private var unhandled = 0
    var toggle: Trigger
    var hold: Trigger
    var onAction: (ShortcutGesture.Action) -> Void = { _ in }
    /// Whether Return and Esc belong to a box that is listening without the keyboard.
    var ownsReturn: () -> Bool = { false }
    /// Whether ⇧ with a dictation key has something to bring back.
    var canReopen: () -> Bool = { false }
    /// Whether a dictation could start now.
    var canStart: () -> Bool = { false }
    /// When a dictation key last went down, on the Mac's own clock.
    private(set) var pressed = CMTime.invalid

    init(toggle: Trigger, hold: Trigger) {
        self.toggle = toggle
        self.hold = hold
    }

    func start() -> Bool {
        let trusted = AXIsProcessTrusted()
        if let tap, CGEvent.tapIsEnabled(tap: tap), filtering == trusted { return true }

        stop()
        guard trusted || CGPreflightListenEventAccess() else { return false }

        let events: [CGEventType] = [
            .flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp
        ]
        let mask = events.reduce(CGEventMask.zero) { $0 | (1 << $1.rawValue) }
        func makeTap(_ location: CGEventTapLocation, _ options: CGEventTapOptions) -> CFMachPort? {
            CGEvent.tapCreate(
                tap: location, place: .headInsertEventTap, options: options,
                eventsOfInterest: mask, callback: { _, type, event, context in
                    if let context {
                        let listener = Unmanaged<ShortcutListener>.fromOpaque(context).takeUnretainedValue()
                        let consume = MainActor.assumeIsolated { listener.receive(event, type: type) }
                        if consume { return nil }
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()
            )
        }

        let active = trusted ? makeTap(.cghidEventTap, .defaultTap) ?? makeTap(.cgSessionEventTap, .defaultTap) : nil
        filtering = active != nil
        guard let port = active ?? makeTap(.cgSessionEventTap, .listenOnly) else { return false }

        tap = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }

    func stop() {
        pending?.cancel()
        gesture = ShortcutGesture()
        captured.removeAll()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    func receive(_ event: CGEvent, type: CGEventType) -> Bool {
        let key: Int
        let down: Bool
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            pending?.cancel()
            gesture = ShortcutGesture()
            captured.removeAll()
            onAction(.endHold)
            return false
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp:
            key = 1000 + Int(event.getIntegerValueField(.mouseEventButtonNumber))
            down = type != .otherMouseUp
        case .flagsChanged:
            key = Int(event.getIntegerValueField(.keyboardEventKeycode))
            down = Trigger(rawValue: key).map { event.flags.contains($0.flag) } ?? true
        case .keyDown, .keyUp:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            // The microphone and standard function-key modes report different codes for F5.
            key = code == 96 ? Trigger.dictation.rawValue : code
            down = type == .keyDown
            if down && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return captured.contains(key)
            }
            if !down && key != Trigger.dictation.rawValue { return captured.remove(key) != nil }
            let plain = event.flags.isDisjoint(with: [.maskControl, .maskCommand, .maskAlternate, .maskShift])
            if filtering, plain, [36, 76, 53].contains(key), ownsReturn() {
                captured.insert(key)
                if key == 53 { break }
                Task { onAction(.paste) }
                return true
            }
        default:
            return false
        }

        let systemKey = key == Trigger.fn.rawValue || key == Trigger.dictation.rawValue
        let modifiers = event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift])
        let isDictationKey = key == toggle.rawValue || key == hold.rawValue
        var isLong = false
        if isDictationKey, let event = NSEvent(cgEvent: event) {
            // This can run late, so a press is timed by its own events.
            let time = CMTime(seconds: event.timestamp, preferredTimescale: 1_000_000_000)
            isLong = (time - pressed).seconds >= 1
            if down { pressed = time }
        }

        let isShifted = event.flags.contains(.maskShift) && event.flags.isDisjoint(with: [.maskControl, .maskCommand])
        let reopens = isShifted && down && isDictationKey && canReopen()
        let consume: Bool
        if systemKey && down {
            consume = (modifiers.isEmpty || reopens) && isDictationKey
            if consume { captured.insert(key) }
        } else {
            consume = down && captured.contains(key) || systemKey && captured.remove(key) != nil
        }

        // A click during a hold picks where the words go, so the hold keeps counting.
        let click = key == 1000 || key == 1001
        if (down && !click) || key == hold.rawValue { pending?.cancel() }
        let input = systemKey && !consume ? nil : key
        guard let action = gesture.change(key: input, down: down, toggle: toggle, hold: hold,
                                          reopens: reopens, starts: canStart() && unhandled == 0, long: isLong) else { return consume }
        if action == .waitForHold {
            pending = Task {
                for _ in 0..<2 {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    if let action = gesture.held() { onAction(action) }
                }
            }
        } else {
            if action == .toggle { unhandled += 1 }
            Task {
                if action == .toggle { unhandled -= 1 }
                onAction(action)
            }
        }
        return consume
    }
}
