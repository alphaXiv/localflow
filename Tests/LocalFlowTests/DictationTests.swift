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
            mic.stop { samples in
                XCTAssertTrue(samples.isEmpty)
                stopped.fulfill()
            }
        }

        mic.start(uid: UUID().uuidString)
        await fulfillment(of: [stopped], timeout: 5)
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
    func testBoundFnPassesThroughNavigationAndStopsFilteringAfterRebinding() async throws {
        let listener = ShortcutListener(toggle: .fn, hold: .rightOption)
        var actions: [ShortcutGesture.Action] = []
        listener.onAction = { actions.append($0) }
        let fn = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true))
        let arrow = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 126, keyDown: true))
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

    @MainActor
    func testPackagedRecognizer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["LOCALFLOW_TEST_APP"], let audio = environment["LOCALFLOW_TEST_AUDIO"] else {
            throw XCTSkip("Provide a built app and a spoken 16 kHz mono Float32 PCM clip.")
        }
        let contents = URL(fileURLWithPath: path).appending(path: "Contents")
        let data = try Data(contentsOf: URL(fileURLWithPath: audio))
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let models = try await Models.prepare(contents: contents) { _ in }
        let engine = Recognizer(contents: contents, models: models)
        try await engine.start()

        let field = DraftTextView()
        let draft = LiveDraft(field: field, start: 0, originalCount: 0)
        var rolling = RollingPreview()
        let opening = try await engine.transcribe(Array(samples.prefix(samples.count * 2 / 3)), pass: .first)
        if let next = rolling.append(opening.text, consumed: opening.consumed) { await draft.update(next) }
        let preview = try await engine.transcribe(Array(samples.dropFirst(rolling.offset)), pass: .continuation) { words in
            if let next = rolling.append(words, partial: true) { await draft.update(next) }
        }
        if let next = rolling.append(preview.text, consumed: preview.consumed) { await draft.update(next) }
        XCTAssertFalse(field.string.isEmpty)
        let text = try await rolling.finish(samples, using: engine)
        XCTAssertFalse(text.isEmpty)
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
        let joined = try await utterance.finish(firstPhrase + samples, using: engine)
        XCTAssertEqual(joined, first.text + " " + text)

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
