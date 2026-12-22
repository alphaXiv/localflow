import AVFoundation
import AppKit
import XCTest
@testable import LocalFlow

final class DictationTests: XCTestCase {
    func testMissingMicrophoneDoesNotFallBackToAnotherInput() async {
        let stopped = expectation(description: "Missing input rejected without recording")
        let mic = Microphone { mic, event in
            guard case .unavailable = event else {
                XCTFail("Unexpected capture on a missing input")
                mic.stop()
                return
            }
            mic.stop { audio in
                XCTAssertTrue(audio.samples.isEmpty)
                stopped.fulfill()
            }
        }

        mic.start(uid: UUID().uuidString)
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testTheMainMicrophoneNeverWaitsForTheSecond() async {
        let connected = DispatchSemaphore(value: 0)
        Microphone.secondQueue.async { connected.wait() }
        let secondStopped = expectation(description: "The second microphone stopped")
        let second = Microphone(on: Microphone.secondQueue) { _, _ in XCTFail("Started after its dictation was over") }
        second.start(uid: UUID().uuidString)
        second.stop { _ in secondStopped.fulfill() }

        let answered = expectation(description: "The main microphone answered")
        let main = Microphone { _, _ in answered.fulfill() }
        main.start(uid: UUID().uuidString)
        await fulfillment(of: [answered], timeout: 5)
        connected.signal()
        await fulfillment(of: [secondStopped], timeout: 5)
    }

    func testTheSecondMicrophoneIsThisMacsOwnUntilSomeoneChooses() {
        var options = SettingsState.Options()
        options.buildsDataset = true
        options.secondMicrophoneUID = nil
        XCTAssertEqual(options.secondInput(beside: "Earbuds", builtIn: "Mac"), "Mac")
        XCTAssertNil(options.secondInput(beside: "Mac", builtIn: "Mac"), "It already hears every word")
        XCTAssertNil(options.secondInput(beside: "Earbuds", builtIn: nil), "Not every Mac has one")

        options.secondMicrophoneUID = "Phone"
        XCTAssertEqual(options.secondInput(beside: "Earbuds", builtIn: "Mac"), "Phone")
        options.buildsDataset = false
        XCTAssertNil(options.secondInput(beside: "Earbuds", builtIn: "Mac"), "Nothing would be saved")

        options.buildsDataset = true
        options.secondMicrophoneUID = ""
        XCTAssertNil(options.secondInput(beside: "Earbuds", builtIn: "Mac"), "Off is a choice too")
    }

    func testWhatIsHeardJustAfterTheReleaseIsKept() async throws {
        let format = try CMAudioFormatDescription(audioStreamBasicDescription: .init(
            mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0))
        let data = try CMBlockBuffer(length: 4)
        try withUnsafeBytes(of: Float(0.5)) { try data.replaceDataBytes(with: $0) }
        let sound = try CMSampleBuffer(dataBuffer: data, formatDescription: format, numSamples: 1,
                                       presentationTimeStamp: .zero, packetDescriptions: [])
        let output = AVCaptureAudioDataOutput(), connection = AVCaptureConnection(inputPorts: [], output: output)

        let mic = Microphone { _, _ in }, stopped = expectation(description: "Stopped")
        // A session without an input opens no microphone.
        Microphone.mainQueue.sync { mic.session = AVCaptureSession() }
        mic.stop(after: 0.5) { audio in
            XCTAssertEqual(audio.samples, [0.5])
            stopped.fulfill()
        }
        Microphone.mainQueue.sync { mic.captureOutput(output, didOutput: sound, from: connection) }
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testAClickOrAMutedMicrophoneIsNoSound() {
        let muted = [Float](repeating: 0.0001, count: 16_000)
        XCTAssertFalse(Microphone.Audio().hasSound)
        XCTAssertFalse(Microphone.Audio(samples: muted + [1] + muted).hasSound)
        XCTAssertTrue(Microphone.Audio(samples: muted + [Float](repeating: 0.01, count: 960)).hasSound)
    }

    @MainActor
    func testDictationShortcutHandlesBothF5ModesAndPassesThroughCommandF5() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }

        for code: CGKeyCode in [176, 96] {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            event.flags = .maskCommand
            XCTAssertFalse(listener.receive(event, type: .keyDown))
            event.flags = []
            XCTAssertFalse(listener.receive(event, type: .keyUp))

            XCTAssertTrue(listener.receive(event, type: .keyDown))
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            XCTAssertTrue(listener.receive(event, type: .keyDown))
            XCTAssertTrue(listener.receive(event, type: .keyUp))
        }
        await Task.yield()
        XCTAssertEqual(actions, [.toggle, .toggle])
    }

    @MainActor
    private func actionsAreHandled() async {
        for _ in 0..<100 { await Task.yield() }
    }

    @MainActor
    func testAKeyThatDoesNothingElseStartsOnItsWayDown() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }

        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: true))
        let button = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: .center))
        button.setIntegerValueField(.mouseEventButtonNumber, value: 4)
        let presses: [(Trigger, CGEvent, CGEventType, CGEventType)] = [
            (.dictation, key, .keyDown, .keyUp), (.mouse5, button, .otherMouseDown, .otherMouseUp)
        ]
        for (trigger, event, down, up) in presses {
            listener.toggle = trigger
            actions = []
            listener.canStart = { true }
            _ = listener.receive(event, type: down)
            await Task.yield()
            XCTAssertEqual(actions, [.toggle])
            _ = listener.receive(event, type: up)
            await Task.yield()
            XCTAssertEqual(actions, [.toggle], "Letting go changes nothing")

            listener.canStart = { false }
            _ = listener.receive(event, type: down)
            await Task.yield()
            XCTAssertEqual(actions, [.toggle], "While it records or can't start, only the release counts")
            _ = listener.receive(event, type: up)
            await Task.yield()
            XCTAssertEqual(actions, [.toggle, .toggle])
        }
    }

    @MainActor
    func testAPressIsTimedByItsEventsHoweverLateTheyAreHandled() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        listener.canStart = { true }
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: true))
        let click = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))

        key.timestamp = 5_000_000_000
        _ = listener.receive(key, type: .keyDown)
        _ = listener.receive(click, type: .leftMouseDown)
        key.timestamp += 1_100_000_000
        _ = listener.receive(key, type: .keyUp)
        await actionsAreHandled()
        XCTAssertEqual(actions, [.toggle, .finish], "Letting go of a long press ends it")
        XCTAssertEqual(listener.pressed.seconds, 5)
    }

    @MainActor
    func testTwoTapsHandledTogetherStartAndEnd() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        listener.canStart = { actions.isEmpty }
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: true))

        for type: CGEventType in [.keyDown, .keyUp, .keyDown] { _ = listener.receive(key, type: type) }
        await actionsAreHandled()
        XCTAssertEqual(actions, [.toggle], "The second press ends it when it is let go")
        _ = listener.receive(key, type: .keyUp)
        await actionsAreHandled()
        XCTAssertEqual(actions, [.toggle, .toggle])
    }

    @MainActor
    func testEscJustBeforeAPressLeavesItAStart() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        listener.canStart = { true }
        let escape = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: true))

        key.timestamp = 5_000_000_000
        _ = listener.receive(escape, type: .keyDown)
        _ = listener.receive(key, type: .keyDown)
        await actionsAreHandled()
        XCTAssertEqual(actions, [.cancel, .toggle])
        key.timestamp += 1_100_000_000
        _ = listener.receive(key, type: .keyUp)
        await actionsAreHandled()
        XCTAssertEqual(actions, [.cancel, .toggle, .finish], "Letting go never starts a recording that stays on")
    }

    @MainActor
    func testAnotherKeyTakesTheRecordingBack() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        listener.canStart = { actions.isEmpty }
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: true))
        let letter = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true))

        _ = listener.receive(key, type: .keyDown)
        XCTAssertFalse(listener.receive(letter, type: .keyDown), "The letter still reaches the app")
        _ = listener.receive(key, type: .keyUp)
        await actionsAreHandled()
        XCTAssertEqual(actions, [.toggle, .takeBack])
    }

    @MainActor
    func testReturnAndEscBelongToABoxThatListensWithoutTheKeyboard() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        func press(_ code: CGKeyCode, _ flags: CGEventFlags = []) throws -> [Bool] {
            try [true, false].map { down in
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
                event.flags = flags
                return listener.receive(event, type: down ? .keyDown : .keyUp)
            }
        }

        listener.ownsReturn = { true }
        XCTAssertEqual(try press(36), [false, false], "Return would reach the app as well")
        listener.filtering = true
        XCTAssertEqual(try press(36), [true, true])
        XCTAssertEqual(try press(53), [true, true])
        XCTAssertEqual(try press(36, .maskCommand), [false, false])
        listener.ownsReturn = { false }
        XCTAssertEqual(try press(36), [false, false])
        await Task.yield()
        XCTAssertEqual(actions, [.paste, .cancel])
    }

    @MainActor
    func testShiftWithADictationKeyReopensWhenThereIsSomethingToReopen() async throws {
        let listener = ShortcutListener(toggle: .dictation, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 96, keyDown: true))
        key.flags = .maskShift
        let shift = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false))
        shift.flags = []
        listener.canStart = { true }

        XCTAssertFalse(listener.receive(key, type: .keyDown))
        XCTAssertFalse(listener.receive(key, type: .keyUp))
        listener.canReopen = { true }
        XCTAssertTrue(listener.receive(key, type: .keyDown))
        XCTAssertFalse(listener.receive(shift, type: .flagsChanged), "Shift can come up first")
        key.flags = []
        XCTAssertTrue(listener.receive(key, type: .keyUp))
        await Task.yield()
        XCTAssertEqual(actions, [.reopen])
    }

    @MainActor
    func testBoundFnPassesThroughNavigationAndStopsFilteringAfterRebinding() async throws {
        let listener = ShortcutListener(toggle: .fn, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        let fn = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true))
        let arrow = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 126, keyDown: true))
        listener.canStart = { true }
        fn.flags = .maskSecondaryFn
        XCTAssertTrue(listener.receive(fn, type: .flagsChanged))
        XCTAssertFalse(listener.receive(arrow, type: .keyDown))
        fn.flags = []
        XCTAssertTrue(listener.receive(fn, type: .flagsChanged))

        fn.flags = .maskSecondaryFn
        XCTAssertTrue(listener.receive(fn, type: .flagsChanged))
        fn.flags = []
        XCTAssertTrue(listener.receive(fn, type: .flagsChanged))
        listener.toggle = .dictation
        fn.flags = .maskSecondaryFn
        XCTAssertFalse(listener.receive(fn, type: .flagsChanged))
        fn.flags = []
        XCTAssertFalse(listener.receive(fn, type: .flagsChanged))
        await Task.yield()
        XCTAssertEqual(actions, [.toggle])
    }

    func testOnlyUnmodifiedTapsToggle() {
        var gesture = ShortcutGesture()
        func change(_ key: Int, _ down: Bool) -> ShortcutGesture.Action? {
            gesture.change(key: key, down: down, toggle: .fn, hold: .rightCommand)
        }

        XCTAssertNil(change(63, true))
        XCTAssertEqual(change(63, false), .toggle)
        XCTAssertNil(change(63, true))
        XCTAssertNil(change(126, true))
        XCTAssertNil(change(63, false))
        XCTAssertEqual(change(54, true), .waitForHold)
        XCTAssertNil(change(8, true))
        XCTAssertNil(gesture.held())
        XCTAssertNil(change(54, false))
    }

    func testModifierClickDoesNotTriggerHandsFreeOrCancelAnotherRecording() {
        var gesture = ShortcutGesture()
        func press(_ key: Int) -> ShortcutGesture.Action? {
            gesture.change(key: key, down: true, toggle: .leftCommand, hold: .rightOption)
        }

        XCTAssertNil(press(55))
        XCTAssertNil(press(1000))
        XCTAssertNil(gesture.change(key: 55, down: false, toggle: .leftCommand, hold: .rightOption))
        XCTAssertEqual(press(61), .waitForHold)
        XCTAssertEqual(gesture.held(), .beginHold)
        XCTAssertEqual(press(8), .cancelHold)
    }

    @MainActor
    func testClickToChooseDestinationDuringPushToTalk() async throws {
        let listener = ShortcutListener(toggle: .fn, hold: .rightOption)
        let began = expectation(description: "Push to talk began")
        let ended = expectation(description: "Recording completed")
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { action in
            actions.append(action)
            if action == .beginHold { began.fulfill() } else { ended.fulfill() }
        }

        let option = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: true))
        option.flags = [.maskAlternate, Trigger.rightOption.flag]
        XCTAssertFalse(listener.receive(option, type: .flagsChanged))
        await fulfillment(of: [began], timeout: 2)

        let click = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        XCTAssertFalse(listener.receive(click, type: .leftMouseDown))
        // A release this soon after recording began would be a tap.
        try await Task.sleep(for: .milliseconds(400))
        option.flags = []
        XCTAssertFalse(listener.receive(option, type: .flagsChanged))
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(actions, [.beginHold, .endHold])
    }

    func testShortPressOfTheHoldKeyIsATapEvenAfterRecordingBegan() {
        var gesture = ShortcutGesture()
        func change(_ key: Int, _ down: Bool) -> ShortcutGesture.Action? {
            gesture.change(key: key, down: down, toggle: .dictation, hold: .fn)
        }

        XCTAssertEqual(change(63, true), .waitForHold)
        XCTAssertEqual(change(63, false), .tap)

        XCTAssertEqual(change(63, true), .waitForHold)
        XCTAssertEqual(gesture.held(), .beginHold)
        XCTAssertEqual(change(63, false), .tap)

        XCTAssertEqual(change(63, true), .waitForHold)
        XCTAssertNil(change(14, true))
        XCTAssertNil(change(63, false))
    }

    func testMouseHoldEndsOnReleaseAndEscapeCancels() {
        var gesture = ShortcutGesture()
        func change(_ key: Int, _ down: Bool) -> ShortcutGesture.Action? {
            gesture.change(key: key, down: down, toggle: .fn, hold: .mouse5)
        }

        XCTAssertEqual(change(1004, true), .waitForHold)
        XCTAssertEqual(gesture.held(), .beginHold)
        XCTAssertNil(gesture.held())
        XCTAssertEqual(change(1004, false), .endHold)
        XCTAssertEqual(change(1004, true), .waitForHold)
        XCTAssertEqual(gesture.held(), .beginHold)
        XCTAssertEqual(change(53, true), .cancel)
        XCTAssertNil(change(1004, false))
    }

    @MainActor
    func testWebEditorRequiresTheFrontWindowWhenAppFocusIsMissing() {
        let pid = getpid()
        let app = AXUIElementCreateApplication(pid)
        let system = AXUIElementCreateSystemWide()
        let editor = AXUIElementCreateApplication(getppid())
        let window = AXUIElementCreateApplication(123456)
        var activeWindow = window

        func resolve() -> Destination? {
            Destination.resolve(pid: pid, canSet: { _, _ in true }) { key, element in
                switch (key, element) {
                case (kAXFocusedUIElementAttribute, system): return editor
                case (kAXFocusedWindowAttribute, app): return activeWindow
                case (kAXWindowAttribute, editor): return window
                case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
                default: return nil
                }
            }
        }

        XCTAssertEqual(resolve()?.secure, false)
        activeWindow = AXUIElementCreateApplication(123457)
        XCTAssertNil(resolve())
    }

    @MainActor
    func testDelayedFocusCannotMoveToAnotherWindow() {
        let app = AXUIElementCreateApplication(getpid())
        let editor = AXUIElementCreateApplication(123456)
        let original = AXUIElementCreateApplication(123457)
        let other = AXUIElementCreateApplication(123458)

        func resolve(active: AXUIElement, owner: AXUIElement) -> Destination? {
            Destination.resolve(pid: getpid(), in: original, canSet: { _, _ in true }) { key, element in
                switch (key, element) {
                case (kAXFocusedWindowAttribute, app): return active
                case (kAXFocusedUIElementAttribute, app): return editor
                case (kAXWindowAttribute, editor): return owner
                case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
                default: return nil
                }
            }
        }

        XCTAssertNotNil(resolve(active: original, owner: original))
        XCTAssertNil(resolve(active: other, owner: other))
        XCTAssertNil(resolve(active: original, owner: other))
    }

    @MainActor
    func testFocusInsideWebEditorUsesItsEditableAncestor() {
        let app = AXUIElementCreateApplication(getpid())
        let child = AXUIElementCreateApplication(123456)
        let editor = AXUIElementCreateApplication(123457)
        let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
            switch (key, element) {
            case (kAXFocusedUIElementAttribute, app): return child
            case (kAXRoleAttribute, child): return kAXStaticTextRole as CFString
            case ("AXEditableAncestor", child): return editor
            case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
            default: return nil
            }
        }
        XCTAssertEqual(target?.secure, false)
    }

    @MainActor
    func testSecureFieldTakesPrecedenceOverSystemFallback() {
        let app = AXUIElementCreateApplication(getpid())
        let password = AXUIElementCreateApplication(getppid())
        let target = Destination.resolve(pid: getpid(), canSet: { _, _ in false }) { key, element in
            switch (key, element) {
            case (kAXFocusedUIElementAttribute, app): return password
            case (kAXSubroleAttribute, password): return kAXSecureTextFieldSubrole as CFString
            case (kAXFocusedUIElementAttribute, _): XCTFail("Looked past a secure field")
            default: break
            }
            return nil
        }
        XCTAssertEqual(target?.secure, true)
    }

    @MainActor
    func testEditableParentWinsOverASelectableWebChild() {
        let app = AXUIElementCreateApplication(getpid())
        let child = AXUIElementCreateApplication(123456)
        let editor = AXUIElementCreateApplication(123457)
        var range = CFRange(location: 0, length: 0)
        let caret = AXValueCreate(.cfRange, &range)
        let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
            switch (key, element) {
            case (kAXFocusedUIElementAttribute, app): return child
            case (kAXRoleAttribute, child): return kAXGroupRole as CFString
            case (kAXSelectedTextRangeAttribute, child): return caret
            case (kAXParentAttribute, child): return editor
            case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
            case (kAXNumberOfCharactersAttribute, editor): return 7 as NSNumber
            default: return nil
            }
        }
        XCTAssertEqual(target?.characterCount, 7)
    }

    @MainActor
    func testColdWebFocusCanArriveThroughTheActiveWindow() {
        let app = AXUIElementCreateApplication(getpid())
        let window = AXUIElementCreateApplication(123455)
        let editor = AXUIElementCreateApplication(123456)
        let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
            switch (key, element) {
            case (kAXFocusedWindowAttribute, app), (kAXWindowAttribute, editor): return window
            case (kAXFocusedUIElementAttribute, window): return editor
            case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
            case (kAXValueAttribute, editor): return "hi 👋" as CFString
            default: return nil
            }
        }
        XCTAssertEqual(target?.characterCount, 5)
    }

    @MainActor
    func testCodeMirrorPlaceholderIsNotPartOfTheDocument() {
        let app = AXUIElementCreateApplication(getpid())
        let editor = AXUIElementCreateApplication(123456)
        var range = CFRange(location: 0, length: 0)
        let caret = AXValueCreate(.cfRange, &range)
        let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
            switch (key, element) {
            case (kAXFocusedUIElementAttribute, app): return editor
            case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
            case (kAXSelectedTextRangeAttribute, editor): return caret
            case (kAXDescriptionAttribute, editor): return "Ask here" as CFString
            case (kAXNumberOfCharactersAttribute, editor): return 9 as NSNumber
            case (kAXValueAttribute, editor): return "Ask here\n" as CFString
            default: return nil
            }
        }
        XCTAssertEqual(target?.characterCount, 0)
    }

    @MainActor
    func testEmptyRichParagraphDoesNotOffsetTheFirstWord() {
        let app = AXUIElementCreateApplication(getpid())
        let editor = AXUIElementCreateApplication(123456)
        var range = CFRange(location: 0, length: 0)
        let caret = AXValueCreate(.cfRange, &range)
        for web in [true, false] {
            let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
                switch (key, element) {
                case (kAXFocusedUIElementAttribute, app): return editor
                case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
                case ("AXEditableAncestor", editor) where web: return editor
                case (kAXSelectedTextRangeAttribute, editor): return caret
                case (kAXNumberOfCharactersAttribute, editor): return 1 as NSNumber
                case (kAXValueAttribute, editor): return "\n" as CFString
                default: return nil
                }
            }
            XCTAssertEqual(target?.characterCount, web ? 0 : 1)
        }
    }

    @MainActor
    func testAnimatedPlaceholderIsNotPartOfTheDocument() {
        let app = AXUIElementCreateApplication(getpid())
        let editor = AXUIElementCreateApplication(123456)
        let line = AXUIElementCreateApplication(123457)
        let words = AXUIElementCreateApplication(123458)
        var range = CFRange(location: 0, length: 0)
        let caret = AXValueCreate(.cfRange, &range)
        for typed in [false, true] {
            let target = Destination.resolve(pid: getpid(), canSet: { _, element in element == editor }) { key, element in
                switch (key, element) {
                case (kAXFocusedUIElementAttribute, app): return editor
                case (kAXRoleAttribute, editor): return kAXTextAreaRole as CFString
                case ("AXEditableAncestor", editor): return editor
                case (kAXSelectedTextRangeAttribute, editor): return caret
                case (kAXPlaceholderValueAttribute, editor): return "Who is working on proofs?" as CFString
                case (kAXNumberOfCharactersAttribute, editor): return 6 as NSNumber
                case (kAXValueAttribute, editor): return "Which\n" as CFString
                case (kAXChildrenAttribute, editor): return [line] as CFArray
                case (kAXRoleAttribute, line): return kAXGroupRole as CFString
                case (kAXChildrenAttribute, line) where typed: return [words] as CFArray
                case (kAXRoleAttribute, words): return kAXStaticTextRole as CFString
                default: return nil
                }
            }
            XCTAssertEqual(target?.characterCount, typed ? 6 : 0)
        }
    }

    @MainActor
    func testFirstWordsLandWhereTheEditorPutsThem() async {
        let placeholder = WebEditor(lead: "", filler: "Reply to the thread\n", drift: 0)
        let paragraphs = WebEditor(lead: "Existing paragraph.\n\n", filler: "\n", drift: 1)
        for editor in [placeholder, paragraphs] {
            guard let before = editor.snapshot(in: NSRange()), let caret = before.selection, let count = before.count else {
                return XCTFail()
            }
            let draft = LiveDraft(field: editor, start: caret.location, originalCount: count)

            await draft.expectUpdate("Let us")
            await draft.expectUpdate("Let's meet")
            XCTAssertEqual(editor.value, editor.lead + "Let's meet")

            await draft.expectUpdate("")
            XCTAssertEqual(editor.value, editor.lead + editor.filler)
            XCTAssertEqual(draft.state, .active)
        }
    }

    @MainActor
    func testSelectableContentDoesNotAuthorizeTyping() {
        let app = AXUIElementCreateApplication(getpid())
        let focus = AXUIElementCreateApplication(123456)
        var range = CFRange(location: 2, length: 0)
        let caret = AXValueCreate(.cfRange, &range)
        for role in [kAXGroupRole, "AXWebArea", kAXStaticTextRole, kAXTextFieldRole, kAXTextAreaRole] {
            let target = Destination.resolve(pid: getpid(), canSet: { _, _ in false }) { key, element in
                switch (key, element) {
                case (kAXFocusedUIElementAttribute, app): return focus
                case (kAXRoleAttribute, focus): return role as CFString
                case (kAXSelectedTextRangeAttribute, focus): return caret
                case (kAXEnabledAttribute, focus) where role == kAXTextFieldRole: return kCFBooleanFalse
                case ("AXReadOnly", focus) where role == kAXTextAreaRole: return kCFBooleanTrue
                default: return nil
                }
            }
            XCTAssertNil(target, role)
        }
    }

    @MainActor
    func testLiveRevisionAndCancellationPreserveSurroundingText() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        editor.string = "Before  after"
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        let draft = LiveDraft(field: editor, start: 7, originalCount: editor.accessibilityNumberOfCharacters())

        await draft.expectUpdate("café 👩🏽‍💻")
        await draft.expectUpdate("café 👩🏽‍💻 tomorrow")
        await draft.expectUpdate("café 👩🏽‍💻 today.")
        XCTAssertEqual(editor.string, "Before café 👩🏽‍💻 today. after")
        XCTAssertEqual(editor.replacements.last, "day.")
        await draft.expectUpdate("café 👩🏽‍💻 today.")
        await draft.expectUpdate("")
        XCTAssertEqual(editor.string, "Before  after")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 7, length: 0))
    }

    @MainActor
    func testOnlyARejectedFirstWriteAllowsFallback() async {
        _ = NSApplication.shared
        for failure in [AXError.attributeUnsupported, .notImplemented, .cannotComplete] {
            let editor = DraftTextView()
            editor.writeFailure = failure
            let draft = LiveDraft(field: editor, start: 0, originalCount: 0)

            await draft.expectUpdate("one", accepted: false)
            await draft.expectUpdate("one more", accepted: false)
            XCTAssertEqual(draft.state, failure == .cannotComplete ? .interrupted : .preview)
            XCTAssertEqual(editor.replacements, ["one"])
        }
    }

    @MainActor
    func testDelayedEditorPublishesEachRevisionOnce() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        editor.onDelayedRead = {}

        await draft.expectUpdate("blue sky")
        await draft.expectUpdate("blue sea")
        XCTAssertEqual(editor.string, "blue sea")
        XCTAssertEqual(editor.replacements, ["blue sky", "ea"])
    }

    @MainActor
    func testConfirmedFinalIsNotReinsertedAfterComposerClears() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)

        await draft.expectUpdate("Already sent.")
        editor.string = ""
        await draft.expectUpdate("Already sent.")

        XCTAssertEqual(editor.replacements, ["Already sent."])
        XCTAssertTrue(editor.string.isEmpty)
        await draft.expectUpdate("A different final.", accepted: false)
    }

    @MainActor
    func testIncompleteSnapshotBetweenWordsDoesNotLoseTheDraft() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)

        await draft.expectUpdate("Hello")
        editor.publishing = true
        await draft.expectUpdate("Hello there.")

        XCTAssertEqual(editor.string, "Hello there.")
        XCTAssertEqual(editor.replacements, ["Hello", " there."])
    }

    @MainActor
    func testCancelWhileTheEditorIsPublishingTheFirstDraft() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        editor.onDelayedRead = { [weak draft] in draft?.cancel() }

        await draft.update("cancel me")
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(editor.replacements, ["cancel me", ""])
    }

    @MainActor
    func testCancelDuringSelectionNeverTypesThePendingCorrection() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        editor.string = "Before  after"
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        let draft = LiveDraft(field: editor, start: 7, originalCount: editor.accessibilityNumberOfCharacters())
        await draft.expectUpdate("blue sky")
        editor.onDelayedRead = { [weak draft] in draft?.cancel() }

        await draft.update("blue sea")
        XCTAssertEqual(editor.string, "Before  after")
        XCTAssertEqual(editor.replacements, ["blue sky", ""])
    }

    @MainActor
    func testUnconfirmedCancellationWarnsOnceAndLeavesManualEditsAlone() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        var warnings = 0
        editor.onDelayedRead = { [weak draft, weak editor] in
            draft?.cancel { warnings += 1 }
            editor?.string = "edited"
        }

        await draft.expectUpdate("sample", accepted: false)
        XCTAssertEqual(warnings, 1)
        XCTAssertEqual(editor.string, "edited")
        XCTAssertEqual(editor.replacements, ["sample"])
    }

    @MainActor
    func testSameLengthManualEditStopsRevisionsAndSurvivesCancellation() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        await draft.expectUpdate("meet soon")
        editor.setSelectedRange(NSRange(location: 5, length: 4))
        editor.setAccessibilitySelectedText("here")
        await draft.expectUpdate("meet tomorrow", accepted: false)
        await draft.expectUpdate("", accepted: false)
        XCTAssertEqual(editor.string, "meet here")
    }

    @MainActor
    func testRollingWindowKeepsVisibleWordsUntilTheContinuationArrives() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        var preview = RollingPreview()
        func show(_ words: String, consumed: Int = 0, partial: Bool = false) async {
            if let next = preview.append(words, consumed: consumed, partial: partial) {
                await draft.update(next)
            }
        }
        await show("meet me on")
        await show("meet", partial: true)
        XCTAssertEqual(editor.string, "meet me on")
        await show("meet me", consumed: 93_200)
        await show("")
        XCTAssertEqual(editor.string, "meet me on")
        await show("on Friday")
        XCTAssertEqual(editor.string, "meet me on Friday")
        await draft.expectUpdate("Meet me on Friday.")
        XCTAssertEqual(editor.string, "Meet me on Friday.")
    }

    @MainActor
    func testTwoPhrasesAreJoinedByTheMarkBetweenThem() async throws {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        var preview = RollingPreview()
        func show(_ words: String, joint: String? = nil, consumed: Int = 0) async {
            if let next = preview.append(words, joint: joint, consumed: consumed) { await draft.update(next) }
        }
        await show("I like the blue one.", consumed: 1)
        await show("So that")
        XCTAssertEqual(editor.string, "I like the blue one. So that", "a draft doesn't know the mark yet")
        await show("so that it suits the curtains.", joint: ",", consumed: 1)
        await show("", consumed: 1)
        XCTAssertEqual(editor.string, "I like the blue one, so that it suits the curtains.")

        // The mode, the size and one sample come with each request.
        let engine = try engine("""
            echo '{"ready":true}'
            head -c 9 > /dev/null
            echo '{"text":"And the wall.","joint":"","phrases":[]}'
            head -c 9 > /dev/null
            echo '{"text":"Paint it?","joint":null,"phrases":[]}'
            """)
        try await engine.start()
        let samples = [Float](repeating: 0, count: 4)
        var final = try await preview.finish(samples, using: engine).text
        XCTAssertEqual(final, "I like the blue one, so that it suits the curtains And the wall.")
        final = try await preview.finish(samples, using: engine).text
        XCTAssertEqual(final, "I like the blue one, so that it suits the curtains. Paint it?")
        await engine.stop()

        editor.setSelectedRange(NSRange(location: 11, length: 4))
        editor.setAccessibilitySelectedText("pink")
        await show("Or not.", joint: ".", consumed: 1)
        XCTAssertEqual(editor.string, "I like the pink one, so that it suits the curtains.", "an edit in the field is never written over")
    }

    @MainActor
    func testMovingCursorStopsWritingEvenAfterItReturns() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        await draft.expectUpdate("hello")
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        await draft.expectUpdate("hello there", accepted: false)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        await draft.expectUpdate("hello again", accepted: false)
        XCTAssertEqual(editor.string, "hello")
    }

    @MainActor
    func testFocusLostDuringCorrectionDoesNotReplaceSelection() async {
        _ = NSApplication.shared
        let editor = DraftTextView()
        let draft = LiveDraft(field: editor, start: 0, originalCount: 0)
        await draft.expectUpdate("blue")
        editor.loseFocusOnSelect = true
        await draft.expectUpdate("green", accepted: false)
        XCTAssertEqual(editor.string, "blue")
    }

    @MainActor
    func testEditorReceivesDictationOnceAndClipboardIsRestored() async {
        _ = NSApplication.shared
        let editor = NSTextView()
        editor.string = "Before  after"
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original", forType: .string)

        let inserted = await withTemporaryPaste("the café", on: board) {
            editor.readSelection(from: board, type: .string)
        }
        XCTAssertTrue(inserted)
        XCTAssertEqual(editor.string, "Before the café after")
        XCTAssertEqual(board.string(forType: .string), "Original")
    }

    @MainActor
    func testPasteRestoresEveryClipboardTypeOnFailure() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        board.setData(Data([1, 2, 3]), forType: .rtf)
        let inserted = await withTemporaryPaste("Dictation", on: board) {
            XCTAssertEqual(board.string(forType: .string), "Dictation")
            return false
        }

        XCTAssertFalse(inserted)
        XCTAssertEqual(board.string(forType: .string), "Before")
        XCTAssertEqual(board.data(forType: .rtf), Data([1, 2, 3]))
    }

    @MainActor
    func testAPasteDuringAnotherStillGivesTheFirstClipboardBack() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        let offer = PasteOffer("Dictation", on: board)
        _ = await withTemporaryPaste("More", on: board) { board.string(forType: .string) == "More" }
        offer.withdraw()
        XCTAssertEqual(board.string(forType: .string), "Before")
    }

    @MainActor
    func testConcurrentCopyWinsOverPasteRestoration() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        let inserted = await withTemporaryPaste("Dictation", on: board) {
            board.clearContents()
            board.setString("New copy", forType: .string)
            return true
        }

        XCTAssertTrue(inserted)
        XCTAssertEqual(board.string(forType: .string), "New copy")
    }

    /// A stand-in for the engine that runs a shell script.
    private func engine(_ script: String) throws -> Recognizer {
        let contents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: contents) }
        let python = contents.appending(path: "Resources/Python/bin/python3")
        try FileManager.default.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        return Recognizer(contents: contents, models: contents, patience: .milliseconds(200))
    }

    func testAnEngineThatStopsAnsweringIsStopped() async throws {
        // As the app does at launch. A write to an engine that has gone then fails instead of ending the process.
        signal(SIGPIPE, SIG_IGN)
        let started = ContinuousClock.now
        let loading = try engine("exec sleep 30")
        do {
            try await loading.start(within: .milliseconds(200))
            XCTFail("The engine was never ready.")
        } catch {}

        let stuck = try engine("echo '{\"ready\":true}'\nexec sleep 30")
        try await stuck.start()
        do {
            // More than a pipe holds, so the request itself gets stuck.
            _ = try await stuck.transcribe([Float](repeating: 0, count: 20_000))
            XCTFail("The engine never answered.")
        } catch {}
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        await stuck.stop()
    }

    func testASecondOpinionCanGiveWayToANewDictation() async throws {
        let phrase = Recognizer.Phrase(samples: 1, text: "Hello there.", candidates: [])
        // The mode, both sizes and one sample come with the phrase.
        let request = try JSONEncoder().encode(phrase).count + 13
        let engine = try engine("""
            echo '{"ready":true}'
            head -c \(request) > /dev/null
            echo '{"interrupted":true}'
            head -c \(request) > /dev/null
            echo '{"heard":{"whisper":"Hi there."},"doubts":[{"start":0,"end":5,"readings":[{"text":"Hi","who":["whisper"]}]}]}'
            """)
        try await engine.start()
        let interrupted = try await engine.secondOpinion(on: phrase, in: [0])
        XCTAssertNil(interrupted)

        let answer = try await engine.secondOpinion(on: phrase, in: [0])
        let opinion = try XCTUnwrap(answer)
        XCTAssertEqual(opinion.heard, ["whisper": "Hi there."])
        XCTAssertEqual(opinion.doubts.map(\.end), [5])
        XCTAssertEqual(opinion.doubts.first?.readings.map(\.text), ["Hi"])
        await engine.stop()
    }

    @MainActor
    func testPackagedRecognizer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["LOCALFLOW_TEST_APP"], let audio = environment["LOCALFLOW_TEST_AUDIO"] else {
            throw XCTSkip("Provide a built app and a spoken 16 kHz mono Float32 PCM clip.")
        }
        let contents = URL(fileURLWithPath: path).appending(path: "Contents")
        let data = try Data(contentsOf: URL(fileURLWithPath: audio))
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let models = try await Models.install(contents: contents) { _ in }
        let engine = Recognizer(contents: contents, models: models)
        try await engine.start()

        let field = DraftTextView()
        let draft = LiveDraft(field: field, start: 0, originalCount: 0)
        var rolling = RollingPreview()
        let opening = try await engine.transcribe(Array(samples.prefix(samples.count * 2 / 3)), pass: .first)
        if let next = rolling.append(opening.text, joint: opening.joint, consumed: opening.consumed) { await draft.update(next) }
        let preview = try await engine.transcribe(Array(samples.dropFirst(rolling.offset)), pass: .continuation) { words in
            if let next = rolling.append(words, partial: true) { await draft.update(next) }
        }
        if let next = rolling.append(preview.text, joint: preview.joint, consumed: preview.consumed) { await draft.update(next) }
        XCTAssertFalse(field.string.isEmpty)
        let (text, phrases) = try await rolling.finish(samples, using: engine)
        XCTAssertFalse(text.isEmpty)
        XCTAssertEqual(phrases.reduce(rolling.offset) { $0 + $1.samples }, samples.count)
        XCTAssertTrue(phrases.allSatisfy { phrase in phrase.candidates.contains { $0.text == phrase.text } })
        let scores = try await engine.score(samples, against: [text, "Seven purple elephants sang loudly."])
        XCTAssertGreaterThan(scores[0], scores[1])
        await draft.expectUpdate(text)
        XCTAssertEqual(field.string, text)
        if let expected = environment["LOCALFLOW_TEST_TEXT"] {
            XCTAssertEqual(text, expected)
        }

        let firstPhrase = samples + [Float](repeating: 0, count: 2 * 16_000)
        var utterance = RollingPreview()
        var partials = [String]()
        let first = try await engine.transcribe(firstPhrase, pass: .first) { words in
            partials.append(words)
        }
        XCTAssertFalse(partials.isEmpty)
        XCTAssertGreaterThan(first.consumed, 0)
        XCTAssertFalse(first.text.isEmpty)
        _ = utterance.append(first.text, consumed: first.consumed)
        let joined = try await utterance.finish(firstPhrase + samples, using: engine).text
        XCTAssertEqual(joined.lowercased().filter(\.isLetter), (first.text + text).lowercased().filter(\.isLetter))

        let shorter = Array(samples.dropFirst(samples.count / 3))
        let withoutDraft = try await engine.transcribe(shorter)
        _ = try await engine.transcribe(samples, pass: .first)
        await engine.interruptDraft()
        let withStaleDraft = try await engine.transcribe(shorter)
        XCTAssertEqual(withStaleDraft.text, withoutDraft.text)

        let silentDraft = try await engine.transcribe([Float](repeating: 0, count: 16_000), pass: .first)
        XCTAssertEqual(silentDraft.text, "")
        await engine.interruptDraft(discard: true)

        let silence = try await engine.transcribe([Float](repeating: 0, count: 31 * 16000)).text
        XCTAssertEqual(silence, "")
        let repeated = try await engine.transcribe(samples).text
        XCTAssertEqual(repeated, text)
        await engine.stop()
    }
}

@MainActor
private final class DraftTextView: NSTextView, DraftField {
    var replacements: [String] = []
    var writeFailure: AXError?
    var loseFocusOnSelect = false
    var onDelayedRead: (() -> Void)?
    var publishing = false

    func snapshot(in range: NSRange) -> (count: Int?, selection: NSRange?, text: String?)? {
        let selection = accessibilitySelectedTextRange()
        if publishing {
            publishing = false
            onDelayedRead?()
            return (nil, selection, nil)
        }
        guard !(loseFocusOnSelect && selection.length > 0),
              let text = accessibilityString(for: range) else { return nil }
        return (accessibilityNumberOfCharacters(), selection, text)
    }

    func select(_ range: NSRange, last: Int) -> Bool {
        setAccessibilitySelectedTextRange(range)
        publishing = onDelayedRead != nil
        return true
    }

    func replaceSelection(with text: String) -> AXError {
        replacements.append(text)
        if let writeFailure { return writeFailure }
        setAccessibilitySelectedText(text)
        publishing = onDelayedRead != nil
        return .success
    }
}

/// An editor as a browser reports it: an empty draft shows `filler`, and the text runs `drift` units ahead of the selection.
@MainActor
private final class WebEditor: DraftField {
    let lead: String
    let filler: String
    let drift: Int
    private var draft = ""
    private var selected = NSRange()

    init(lead: String, filler: String, drift: Int) {
        self.lead = lead
        self.filler = filler
        self.drift = drift
    }

    var value: String { lead + (draft.isEmpty ? filler : draft) }
    private var origin: Int { lead.utf16.count - drift }

    func snapshot(in range: NSRange) -> (count: Int?, selection: NSRange?, text: String?)? {
        let value = value as NSString
        let text = NSMaxRange(range) <= value.length ? value.substring(with: range) : nil
        return (value.length, NSRange(location: origin + selected.location, length: selected.length), text)
    }

    func select(_ range: NSRange, last: Int) -> Bool {
        selected = NSRange(location: range.location - origin, length: range.length)
        return true
    }

    func replaceSelection(with text: String) -> AXError {
        draft = (draft as NSString).replacingCharacters(in: selected, with: text)
        selected = NSRange(location: selected.location + text.utf16.count, length: 0)
        return .success
    }
}

private extension LiveDraft {
    func expectUpdate(_ words: String, accepted: Bool = true, file: StaticString = #filePath, line: UInt = #line) async {
        let result = await update(words)
        XCTAssertEqual(result, accepted, file: file, line: line)
    }
}
