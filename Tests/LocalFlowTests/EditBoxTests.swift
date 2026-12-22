import AppKit
import Carbon.HIToolbox
import CoreMedia
import XCTest
@testable import LocalFlow

/// Drives the box with real key events. Its window stays off the screen, and a clipboard of its own stands in for the Mac's.
final class EditBoxTests: XCTestCase {
    /// The app that LocalFlow pastes into.
    @MainActor
    private final class Mac {
        let clipboard = NSPasteboard(name: .init("org.alphaxiv.localflow.tests." + UUID().uuidString))
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "dictations")
        var frontApp: NSRunningApplication? = .current
        var isSecure = false
        var canPaste = true
        var saves: Bool
        var takesPastes = true
        var pastePresses = 0
        var pasted: [String] = []
        /// Whether the box asked for the keyboard, each time it was shown.
        var shown: [Bool] = []
        var onShow: () -> Void = {}
        /// The clipboard's count when ⌘V was last pressed.
        var changes = 0

        init(saves: Bool = true) {
            self.saves = saves
            _ = NSApplication.shared
            clipboard.clearContents()
            clipboard.setString("copied before", forType: .string)
        }

        func paste() { pasted.append(clipboard.string(forType: .string) ?? "") }

        var surroundings: EditBox.Surroundings {
            .init(
                frontApp: { self.frontApp }, isSecure: { self.isSecure }, canPaste: { self.canPaste }, clipboard: clipboard,
                pressPaste: { _ in
                    MainActor.assumeIsolated {
                        self.pastePresses += 1
                        self.changes = self.clipboard.changeCount
                        if self.takesPastes { self.paste() }
                    }
                    return true
                },
                show: {
                    self.shown.append($1)
                    self.onShow()
                })
        }

        func box() -> EditBox {
            let box = EditBox(folder: { self.saves ? self.folder : nil }, in: surroundings)
            // A panel like this takes the real keyboard when a test sends it keys, even off the screen.
            box.styleMask.remove(.nonactivatingPanel)
            return box
        }

        var rows: [SavedDictation] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let lines = (try? String(contentsOf: folder.appending(path: "dictations.jsonl"), encoding: .utf8)) ?? ""
            return lines.split(separator: "\n").compactMap { try? decoder.decode(SavedDictation.self, from: Data($0.utf8)) }
        }
    }

    @MainActor
    private func send(_ type: NSEvent.EventType, _ key: Int, _ characters: String = "", _ flags: NSEvent.ModifierFlags = [],
                      repeats: Bool = false, to box: EditBox) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: box.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: UInt16(key)))
        // An application offers shortcuts to the window before it sends the key.
        if type != .keyDown || !flags.contains(.command) || !box.performKeyEquivalent(with: event) { box.sendEvent(event) }
    }

    @MainActor
    private func press(_ key: Int, _ characters: String = "", _ flags: NSEvent.ModifierFlags = [], in box: EditBox) throws {
        try send(.keyDown, key, characters, flags, to: box)
        try send(.keyUp, key, characters, flags, to: box)
    }

    @MainActor
    private func type(_ words: String, in box: EditBox) throws {
        for letter in words { try press(kVK_ANSI_A, String(letter), in: box) }
    }

    @MainActor
    private func dictate(_ words: String, samples: [Float] = [0, 0.5, -1], in box: EditBox) {
        box.listen()
        box.write(String(words.prefix(3)))
        box.takeKeyboard()
        box.settle(words, phrases: [.init(samples: samples.count, text: words, candidates: [])], audio: .init(name: "Desk Mic", samples: samples),
                   began: Date(timeIntervalSince1970: 0))
    }

    @MainActor
    private func wait(_ seconds: Double = 10, for condition: () -> Bool) async {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @MainActor
    func testReturnPastesTheEditedWordsSavesThemAndGivesTheClipboardBack() async throws {
        let mac = Mac(), box = mac.box()
        box.score = { samples, texts in
            XCTAssertEqual(samples, [0, 0.5, -1])
            return texts.map { $0.contains("cloud") ? -0.2 : -0.9 }
        }
        box.listen()
        XCTAssertEqual(mac.shown, [false], "the app keeps the keyboard while someone speaks")
        let start = box.beadPlace.center
        box.write("restart the")
        XCTAssertGreaterThan(box.beadPlace.center.x, start.x + 40, "the bead follows the words")
        try type("x", in: box)
        XCTAssertEqual(box.text.string, "restart the")
        try press(kVK_Return, "\r", .shift, in: box)
        XCTAssertEqual(box.text.string, "restart the")
        box.takeKeyboard()
        XCTAssertEqual(mac.shown.last, true)
        let late = try XCTUnwrap(DateComponents(calendar: .current, year: 2030, month: 1, day: 2, hour: 23).date)
        box.settle("restart the clod", phrases: [.init(samples: 3, text: "restart the clod", candidates: [])],
                   audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]), began: late)

        XCTAssertEqual(box.text.selectedRange(), NSRange(location: 16, length: 0))
        for _ in 0..<2 { try press(kVK_Delete, "\u{7F}", in: box) }
        try type("oud", in: box)
        try press(kVK_Return, "\r", .shift, in: box)
        try type("now", in: box)
        try press(kVK_Return, "\r", in: box)
        XCTAssertFalse(box.isOpen)

        await wait { mac.rows.count == 2 && box.isPasted }
        XCTAssertEqual(mac.pasted, ["restart the cloud\nnow "])
        let row = try XCTUnwrap(mac.rows.last)
        XCTAssertEqual(row.wrote, "restart the clod")
        XCTAssertEqual(row.after, "restart the cloud\nnow")
        XCTAssertEqual(row.id, mac.rows.first?.id, "the weighed row replaces the one saved at once")
        XCTAssertEqual(row.changes.map(\.kind), [.fix])
        XCTAssertEqual(row.review, "unchecked")
        XCTAssertEqual(row.at, late)
        XCTAssertTrue(try String(contentsOf: mac.folder.appending(path: "dictations.jsonl"), encoding: .utf8).contains(#""at":"2030-01-02T23:00:00"#),
                      "in local time, so an evening belongs to its own day")
        XCTAssertEqual(row.build, try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String))
        XCTAssertEqual(try Data(contentsOf: mac.folder.appending(path: row.recordings[0].audio)), wav([0, 0.5, -1]))

        await wait { mac.clipboard.string(forType: .string) == "copied before" }
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testAPasteNobodyTakesGivesTheClipboardBackAndThenTheWords() async throws {
        let mac = Mac(saves: false), box = mac.box()
        mac.takesPastes = false
        dictate("see you at noon", in: box)
        var landed = 0
        box.onLanded = { landed += 1 }
        var copied: String?
        mac.onShow = { copied = mac.clipboard.string(forType: .string) }
        try press(kVK_Return, "\r", in: box)
        await wait { box.isOpen }
        XCTAssertEqual(copied, "copied before", "a paste by hand can't bring in the old words now")
        XCTAssertEqual(mac.shown.last, false, "typing in the app goes on undisturbed")
        XCTAssertFalse(box.isPasted)
        XCTAssertEqual(landed, 0)

        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.intersects(box.frame) }?.visibleFrame)
        XCTAssertEqual(box.frame.maxY, screen.maxY - 14, "out of the way of what has to be clicked")
        XCTAssertEqual(box.view.main.parts.first, .text("Paste again"))

        // Another app is clicked, and then the box.
        mac.takesPastes = true
        mac.frontApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        box.becomeKey()
        try type("s", in: box)
        XCTAssertEqual(box.frame.maxY, screen.maxY - 14)
        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["see you at noons "])
        XCTAssertEqual(landed, 1)
    }

    @MainActor
    func testASlowAppGetsTheWordsAndTheBoxStaysAway() async throws {
        let mac = Mac(saves: false), box = mac.box()
        mac.takesPastes = false
        dictate("see you at noon", in: box)
        try press(kVK_Return, "\r", in: box)
        await wait { mac.pastePresses == 1 }
        let shown = mac.shown.count
        try await Task.sleep(for: .seconds(2))
        mac.paste()
        await wait { box.isPasted }
        await wait { mac.clipboard.string(forType: .string) == "copied before" }
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
        XCTAssertEqual(mac.pasted, ["see you at noon "])
        XCTAssertEqual(mac.shown.count, shown)
        XCTAssertFalse(box.isOpen)
    }

    @MainActor
    func testAHeldReturnStaysInTheBoxUntilItIsLetGo() async throws {
        let mac = Mac(saves: false), box = mac.box()
        dictate("see you at noon", in: box)
        try send(.keyDown, kVK_Return, "\r", to: box)
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(50))
            try send(.keyDown, kVK_Return, "\r", repeats: true, to: box)
        }
        XCTAssertTrue(box.isOpen)
        XCTAssertEqual(box.alphaValue, 1, "a key that never comes up can't hide the words")
        XCTAssertEqual(mac.pasted, [])

        try send(.keyUp, kVK_Return, "\r", to: box)
        XCTAssertFalse(box.isOpen)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["see you at noon "])
    }

    @MainActor
    func testAnotherWindowTakingTheKeyboardWhileReturnIsHeldBringsTheWordsBack() async throws {
        let mac = Mac(saves: false), box = mac.box()
        dictate("see you at noon", in: box)
        try send(.keyDown, kVK_Return, "\r", to: box)
        XCTAssertEqual(box.alphaValue, 0)
        box.resignKey()
        XCTAssertEqual(box.alphaValue, 1)

        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(mac.shown.last, false, "the other window keeps the keyboard")
        try type("s", in: box)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(box.isOpen)
        XCTAssertEqual(box.text.string, "see you at noons")
        XCTAssertEqual(mac.pasted, [])
        box.close()
    }

    @MainActor
    func testPastesKeepTheirOrderAndNoneTakesTheClipboardFromTheOneBefore() async throws {
        let mac = Mac(saves: false), boxes = [mac.box(), mac.box(), mac.box()]
        for (box, words) in zip(boxes, ["see you at noon", "bring a coat", "and an umbrella"]) {
            dictate(words, in: box)
            try press(kVK_Return, "\r", in: box)
        }
        await wait { mac.pasted.count == 1 }
        mac.takesPastes = false
        await wait { mac.pastePresses == 2 }

        // This app reads the clipboard late, and then once more.
        try await Task.sleep(for: .milliseconds(1_500))
        mac.paste()
        mac.takesPastes = true
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(mac.clipboard.string(forType: .string), "bring a coat ")
        await wait { mac.pasted.count == 3 }
        XCTAssertEqual(mac.pasted, ["see you at noon ", "bring a coat ", "and an umbrella "])
        await wait { mac.clipboard.string(forType: .string) == "copied before" }
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
    }

    @MainActor
    func testReopeningABoxTakesItsReturnBack() async throws {
        let mac = Mac(saves: false), first = mac.box(), second = mac.box()
        for (box, words) in [(first, "see you at noon"), (second, "bring a coat")] {
            dictate(words, in: box)
            try press(kVK_Return, "\r", in: box)
        }
        await wait { mac.pasted.count == 1 }
        mac.frontApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        second.reopen()
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertEqual(mac.pasted, ["see you at noon "])
        XCTAssertTrue(second.isOpen)

        try press(kVK_Return, "\r", in: second)
        await wait { mac.pasted.count == 2 }
        XCTAssertEqual(mac.pasted, ["see you at noon ", "bring a coat "])
    }

    @MainActor
    func testAnOldPasteLeavesAReopenedBoxAlone() async throws {
        let mac = Mac(), box = mac.box()
        for lands in [false, true] {
            mac.takesPastes = false
            mac.pastePresses = 0
            dictate("see you at noon", in: box)
            try press(kVK_Return, "\r", in: box)
            await wait { mac.pastePresses == 1 }
            box.reopen()
            try type("s", in: box)
            let shown = mac.shown.count
            if lands {
                // The app reads the clipboard late.
                try await Task.sleep(for: .milliseconds(1_500))
                mac.paste()
            }
            await wait { mac.clipboard.changeCount > mac.changes }
            XCTAssertFalse(box.isPasted, "what landed is not what the box holds now")
            XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
            XCTAssertEqual(mac.shown.count, shown, "the old paste has nothing to say")
            XCTAssertTrue(box.isOpen)
            XCTAssertTrue(box.text.string.hasSuffix("see you at noons"))
        }
        XCTAssertEqual(mac.pasted, ["see you at noons see you at noon "], "not what was copied before")

        mac.takesPastes = true
        try press(kVK_Return, "\r", in: box)
        await wait { mac.pasted.count == 2 }
        XCTAssertEqual(mac.pasted.last, box.text.string + " ")
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testDictatingIntoOrReopeningABoxTakesAHeldReturnBack() async throws {
        let mac = Mac(saves: false), box = mac.box()
        dictate("see you at noon", in: box)
        try send(.keyDown, kVK_Return, "\r", to: box)
        dictate("bring a coat", in: box)
        try send(.keyUp, kVK_Return, "\r", to: box)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.pasted, [])
        XCTAssertTrue(box.isOpen)

        try send(.keyDown, kVK_Return, "\r", to: box)
        box.reopen()
        try type("s", in: box)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.pasted, [])
        XCTAssertTrue(box.isOpen)
        XCTAssertEqual(box.text.string, "see you at noon bring a coats")
        try press(kVK_Return, "\r", in: box)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["see you at noon bring a coats "])
    }

    @MainActor
    func testLosingTheKeyboardBeforeTheLastWordsArriveLeavesThemInTheBox() async throws {
        let mac = Mac(saves: false), box = mac.box()
        box.listen()
        box.write("see you")
        box.takeKeyboard()
        try send(.keyDown, kVK_Return, "\r", to: box)
        box.resignKey()
        box.settle("see you at noon", phrases: [.init(samples: 3, text: "see you at noon", candidates: [])], audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]),
                   began: .now)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.pasted, [])
        XCTAssertTrue(box.isOpen)
        XCTAssertEqual(box.text.string, "see you at noon")
        box.close()
    }

    @MainActor
    func testQuittingWaitsForEveryPasteAndLosesOnlyWordsInABox() async throws {
        let mac = Mac(saves: false), first = mac.box(), second = mac.box()
        first.takeKeyboard()
        XCTAssertEqual(EditBox.unsent, [], "an empty box has nothing to lose")
        dictate("see you at noon", in: first)
        XCTAssertEqual(EditBox.unsent, ["see you at noon"])

        mac.takesPastes = false
        try press(kVK_Return, "\r", in: first)
        await wait { mac.pastePresses == 1 }
        dictate("bring bread", in: second)
        try press(kVK_Return, "\r", in: second)
        Task {
            // The first app is slow to read.
            try? await Task.sleep(for: .seconds(1))
            mac.takesPastes = true
            mac.paste()
        }
        await PasteOffer.latest?.value
        XCTAssertEqual(mac.pasted, ["see you at noon ", "bring bread "])
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
        XCTAssertEqual(EditBox.unsent, [])
    }

    @MainActor
    func testQuittingAfterCopyingSomethingElseBringsUnreadWordsBackFirst() async throws {
        let mac = Mac(saves: false), box = mac.box()
        mac.takesPastes = false
        dictate("see you at noon", in: box)
        try press(kVK_Return, "\r", in: box)
        await wait { mac.pastePresses == 1 }
        mac.clipboard.clearContents()
        mac.clipboard.setString("copied since", forType: .string)
        await PasteOffer.latest?.value
        XCTAssertEqual(EditBox.unsent, ["see you at noon"])
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied since")
        box.close()
    }

    @MainActor
    func testSwitchingAppsWhileTheClipboardIsPutAsidePastesNothing() async throws {
        @MainActor
        final class SlowCopy: NSObject, NSPasteboardItemDataProvider {
            let onRead: () -> Void
            init(onRead: @escaping () -> Void) { self.onRead = onRead }

            nonisolated func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                item.setString("copied before", forType: type)
                MainActor.assumeIsolated { onRead() }
            }
        }
        let mac = Mac(saves: false), box = mac.box(), item = NSPasteboardItem()
        let copy = SlowCopy { mac.frontApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first }
        item.setDataProvider(copy, forTypes: [.string])
        mac.clipboard.clearContents()
        mac.clipboard.writeObjects([item])

        dictate("see you at noon", in: box)
        try press(kVK_Return, "\r", in: box)
        XCTAssertFalse(box.isOpen)
        await wait { box.isOpen }
        XCTAssertEqual(mac.pasted, [])
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
        box.close()
    }

    @MainActor
    func testSavingEndsWithItsSettingAndDeletedRecordingsStayDeleted() async throws {
        let mac = Mac(), old = mac.box(), new = mac.box()
        var scored: CheckedContinuation<Void, Never>?
        old.score = { _, _ in
            await withCheckedContinuation { scored = $0 }
            return [-1, -0.5]
        }
        dictate("restart the clod", in: old)
        try type("s", in: old)
        try press(kVK_Return, "\r", in: old)
        await wait { scored != nil }
        XCTAssertEqual(mac.rows.count, 1)

        EditBox.deletions += 1
        try FileManager.default.removeItem(at: mac.folder)
        dictate("bring a coat", in: new)
        try press(kVK_Return, "\r", in: new)
        scored?.resume()
        old.reopen()
        try press(kVK_Return, "\r", in: old)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.rows.map(\.after), ["bring a coat"])

        await wait { new.isPasted }
        new.reopen()
        mac.saves = false
        try type("s", in: new)
        try press(kVK_Return, "\r", in: new)
        XCTAssertFalse(new.isOpen)
        XCTAssertEqual(mac.rows.map(\.after), ["bring a coat"])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testALateSecondRecordingJoinsItsRowUnlessEverythingWasDeleted() async throws {
        for isDeleted in [false, true] {
            let mac = Mac(), box = mac.box()
            defer { try? FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent()) }
            let (recordings, send) = AsyncStream<Microphone.Audio>.makeStream()
            let main = Microphone.Audio(name: "Desk Mic", samples: [0, 0.5, -1], start: CMTime(value: 10, timescale: 10),
                                        end: CMTime(value: 14, timescale: 10), mode: 2)
            let second = Task {
                var arriving = recordings.makeAsyncIterator()
                return await arriving.next()!
            }
            // The engine stays busy, so no change is ever scored.
            box.score = { _, _ in
                try? await Task.sleep(for: .seconds(60))
                return nil
            }
            box.listen()
            box.takeKeyboard()
            box.settle("bring a coat", phrases: [.init(samples: 3, text: "bring a coat", candidates: [])], audio: main, began: .now,
                       second: second)
            try type("s", in: box)
            try press(kVK_Return, "\r", in: box)
            await wait { box.isPasted }
            XCTAssertEqual(mac.pasted, ["bring a coats "])
            XCTAssertEqual(mac.rows.last?.recordings.map(\.microphone), ["Desk Mic"])

            if isDeleted {
                EditBox.deletions += 1
                try FileManager.default.removeItem(at: mac.folder)
                let next = mac.box()
                dictate("open the door", in: next)
                try press(kVK_Return, "\r", in: next)
            }
            let heard = [Float](repeating: 0.25, count: 640)
            send.yield(.init(name: "Phone", samples: heard, start: CMTime(value: 13, timescale: 10), end: CMTime(value: 15, timescale: 10)))
            await wait(isDeleted ? 0.3 : 10) { mac.rows.last?.recordings.count == 2 }

            let row = try XCTUnwrap(mac.rows.last)
            XCTAssertEqual(row.wrote, isDeleted ? "open the door" : "bring a coat")
            XCTAssertEqual(row.recordings.count, isDeleted ? 1 : 2)
            let files = try FileManager.default.contentsOfDirectory(atPath: mac.folder.appending(path: "audio").path)
            XCTAssertEqual(files.count, row.recordings.count)
            guard !isDeleted else { continue }

            XCTAssertEqual(row.id, mac.rows.first?.id)
            XCTAssertEqual(row.microphoneMode, 2)
            XCTAssertEqual(row.recordings.map(\.hostDurationSeconds), [0.4, 0.2])
            XCTAssertEqual(row.recordings.map(\.startOffsetSeconds), [nil, 0.3])
            XCTAssertEqual(try Data(contentsOf: mac.folder.appending(path: row.recordings[0].audio)), wav([0, 0.5, -1]))
            XCTAssertEqual(try Data(contentsOf: mac.folder.appending(path: row.recordings[1].audio)), wav(heard))

            // Correcting it later keeps both.
            box.reopen()
            try type("!", in: box)
            try press(kVK_Return, "\r", in: box)
            XCTAssertEqual(mac.rows.last?.after, "bring a coats!")
            XCTAssertEqual(mac.rows.last?.recordings.map(\.audio), row.recordings.map(\.audio))
        }
    }

    @MainActor
    func testASilentSecondMicrophoneLeavesItsReasonInTheRow() async throws {
        let mac = Mac(), box = mac.box()
        box.listen()
        box.takeKeyboard()
        box.settle("bring a coat", phrases: [.init(samples: 3, text: "bring a coat", candidates: [])],
                   audio: .init(name: "Desk Mic", samples: [0, 0.5, -1], start: CMTime(value: 1, timescale: 1)), began: .now,
                   second: Task { .init(name: "Phone", samples: .init(repeating: 0, count: 640), start: CMTime(value: 1, timescale: 1)) })
        try press(kVK_Return, "\r", in: box)
        await wait { mac.rows.last?.missingRecording != nil }
        let row = try XCTUnwrap(mac.rows.last)
        XCTAssertEqual(row.missingRecording?.microphone, "Phone")
        XCTAssertEqual(row.missingRecording?.why.rawValue, "silent")
        XCTAssertEqual(row.recordings.map(\.microphone), ["Desk Mic"])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testDeletingEverythingWhileSpeakingLeavesThatRecordingUnsaved() async throws {
        let mac = Mac(), box = mac.box()
        box.listen()
        box.write("bring a")
        EditBox.deletions += 1
        box.takeKeyboard()
        box.settle("bring a coat", phrases: [.init(samples: 3, text: "bring a coat", candidates: [])], audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]),
                   began: Date(timeIntervalSince1970: 0))
        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["bring a coat "])
        XCTAssertEqual(mac.rows.count, 0)
    }

    @MainActor
    func testPunctuationAfterAChoiceIsDrawnInsideItAndStaysInTheText() async throws {
        let mac = Mac(saves: false), box = mac.box()
        dictate("restart the clod, then go", in: box)
        await box.consider(heard([(12, 16, "cloud")]), on: 0, of: 0)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC}, then go")
        var pill = try XCTUnwrap(box.text.frame(ofChoiceAt: 12))
        XCTAssertLessThan(box.text.caretPoint(at: 13).x, pill.maxX - 11, "the caret can stand before the comma")
        XCTAssertGreaterThan(box.text.caretPoint(at: 14).x, pill.maxX, "and after it")
        let comma = NSRect(x: box.text.caretPoint(at: 13).x, y: pill.midY, width: 4, height: 10)
        let picture = try XCTUnwrap(box.text.bitmapImageRepForCachingDisplay(in: comma))
        box.appearance = NSAppearance(named: .aqua)
        box.text.cacheDisplay(in: comma, to: picture)
        let darkest = (0..<picture.pixelsWide * picture.pixelsHigh).compactMap {
            picture.colorAt(x: $0 % picture.pixelsWide, y: $0 / picture.pixelsWide)?.usingColorSpace(.deviceRGB)?.brightnessComponent
        }.min()
        XCTAssertLessThan(try XCTUnwrap(darkest), 0.4, "the fill of a live choice doesn't hide it")

        box.text.setSelectedRange(NSRange(location: 13, length: 0))
        try type("s", in: box)
        pill = try XCTUnwrap(box.text.frame(ofChoiceAt: 12))
        XCTAssertGreaterThan(box.text.caretPoint(at: 13).x, pill.maxX, "a letter is no punctuation")
        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["restart the clods, then go "])

        for marks in ["?", ".”"] {
            let other = mac.box()
            dictate("restart the clod\(marks) Then go", in: other)
            await other.consider(heard([(12, 16, "cloud")]), on: 0, of: 0)
            pill = try XCTUnwrap(other.text.frame(ofChoiceAt: 12))
            XCTAssertLessThan(other.text.caretPoint(at: 13).x, pill.maxX - 11)
            XCTAssertEqual(other.text.caretPoint(at: 13 + marks.count).x, pill.maxX + 5, accuracy: 1, "what follows stays where it was")
            other.close()
        }

        // Somewhere near the end of a line only the dash has to go to the next one.
        var alone = 0
        for count in 120..<150 {
            let line = mac.box()
            dictate(String(repeating: "i", count: count) + " clod— go", in: line)
            await line.consider(heard([(count + 1, count + 5, "cloud")]), on: 0, of: 0)
            let pill = try XCTUnwrap(line.text.frame(ofChoiceAt: count + 1)), dash = line.text.caretPoint(at: count + 2)
            if dash.y > pill.maxY {
                XCTAssertEqual(dash.x, line.text.textContainerOrigin.x, "it starts that line")
                alone += 1
            }
            line.close()
        }
        XCTAssertGreaterThan(alone, 0)
    }

    @MainActor
    func testALightEndsWithTheLastLetterOfEachLine() throws {
        let box = Mac(saves: false).box(), words = Array(repeating: "several rather long words", count: 12).joined(separator: " ")
        dictate(words, in: box)
        let boxes = box.text.boxes(for: NSRange(location: 0, length: words.count)).map { $0.maxX.rounded() }
        let ends = words.indices.map { words.distance(from: words.startIndex, to: $0) }.filter {
            box.text.caretPoint(at: $0 + 1).y > box.text.caretPoint(at: $0).y
        }.map { (box.text.caretPoint(at: $0).x + 3).rounded() }
        XCTAssertGreaterThan(ends.count, 1)
        XCTAssertEqual(boxes.dropLast(), ends[...])
        box.close()
    }

    @MainActor
    func testScrolledWordsFadeWithoutTouchingTheOutline() throws {
        let box = Mac(saves: false).box(), view = box.view, clip = view.scroll.contentView
        dictate(Array(repeating: "word", count: 1_000).joined(separator: " "), in: box)
        func outline(at y: CGFloat) throws -> [NSColor?] {
            clip.scroll(to: NSPoint(x: 0, y: y))
            let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)), scale = CGFloat(picture.pixelsWide) / view.bounds.width
            view.cacheDisplay(in: view.bounds, to: picture)
            // Down the left side, and across the corner.
            let places = (0..<Int(view.bounds.height)).map { (0, $0) } + (0..<8).map { ($0, 7 - $0) }
            return places.map { picture.colorAt(x: Int(CGFloat($0.0) * scale), y: Int(CGFloat($0.1) * scale)) }
        }
        let still = try outline(at: 0), scrolled = try outline(at: 300)
        XCTAssertEqual(view.scroll.contentView.bounds.minY, 300)
        XCTAssertEqual(zip(still, scrolled).count { $0 != $1 }, 0, "pixels of the outline changed")
        box.close()
    }

    /// Whisper heard other words between two places of the phrase.
    private func heard(_ places: [(from: Int, to: Int, words: String)]) -> Recognizer.SecondOpinion {
        .init(heard: ["whisper": "heard again"], doubts: places.map {
            .init(start: $0.from, end: $0.to, readings: [.init(text: $0.words, who: ["whisper"], gap: nil)])
        })
    }

    @MainActor
    func testArrowsAnswerOneChoiceAfterAnotherAndTheRestIsNotCalledChecked() async throws {
        let mac = Mac(), box = mac.box()
        dictate("restart the clod by noon on Friday", in: box)
        await box.consider(heard([(12, 16, "cloud"), (20, 24, "nine"), (25, 27, "in"), (28, 34, "")]), on: 0, of: 0)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by \u{FFFC} \u{FFFC} \u{FFFC}", "nothing is filled in")

        let end = "\u{F703}", back = "\u{F702}"
        try press(kVK_RightArrow, end, in: box)
        try press(kVK_LeftArrow, back, in: box)
        XCTAssertEqual(box.text.string, "restart the cloud by nine \u{FFFC} \u{FFFC}")
        try press(kVK_RightArrow, end, in: box)
        XCTAssertEqual(box.text.string, "restart the cloud by nine \u{FFFC}", "words left out take their space along")
        try press(kVK_LeftArrow, back, .option, in: box)
        try press(kVK_LeftArrow, back, in: box)
        XCTAssertEqual(box.text.textStorage?.choices.count, 1, "after the caret moved, the arrows go on moving it")

        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["restart the cloud by nine on "])
        let row = try XCTUnwrap(mac.rows.last), doubts = try XCTUnwrap(row.doubts)
        XCTAssertEqual(doubts.map(\.asked), [["clod", "cloud"], ["nine", "noon"], ["in", "on"], ["Friday", ""]])
        XCTAssertEqual(doubts.map(\.outcome), [.arrow, .arrow, .unchecked, .arrow])
        XCTAssertEqual(doubts.map(\.pasted), ["cloud", "nine", "on", ""])
        XCTAssertEqual(row.after, "restart the cloud by nine on")
        XCTAssertEqual(row.phrases[0].heard, ["whisper": "heard again"])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testAChoiceCanBeClickedOrTypedOverAndUndone() async throws {
        let mac = Mac(), box = mac.box()
        dictate("restart the clod by noon", in: box)
        await box.consider(heard([(12, 16, "cloud"), (20, 24, "nine")]), on: 0, of: 0)

        try press(kVK_Tab, "\t", in: box)
        try press(kVK_Tab, "\t", in: box)
        try press(kVK_Space, " ", in: box)
        XCTAssertEqual(box.text.textStorage?.choices.count, 2)
        try type("one sharp, please", in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by one sharp, please")

        let index = try XCTUnwrap(box.text.textStorage?.choices.first?.index), frame = try XCTUnwrap(box.text.frame(ofChoiceAt: index))
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: box.text.convert(NSPoint(x: frame.maxX - 8, y: frame.midY), to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: box.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        box.text.mouseDown(with: click)
        XCTAssertEqual(box.text.string, "restart the cloud by one sharp, please")

        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by one sharp, please")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by \u{FFFC}")
        for _ in 0..<2 { try press(kVK_ANSI_Z, "Z", [.command, .shift], in: box) }
        XCTAssertEqual(box.text.string, "restart the cloud by one sharp, please")
        box.text.setSelectedRange(NSRange(location: 17, length: 0))
        try type(" now", in: box)

        try press(kVK_Return, "\r", .option, in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.rows.last?.doubts?.map(\.outcome), [.click, .typed])
        XCTAssertEqual(mac.rows.last?.doubts?.map(\.pasted), ["cloud", "one sharp"])
        XCTAssertEqual(mac.rows.last?.after, "restart the cloud now by one sharp, please")
        XCTAssertEqual(mac.rows.last?.later, true)
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testATypedAnswerEndsWhereTheCaretLeavesIt() async throws {
        let mac = Mac(), box = mac.box()
        dictate("ask cloud", in: box)
        await box.consider(heard([(4, 9, "clod")]), on: 0, of: 0)
        try press(kVK_Tab, "\t", in: box)
        try type("Wii", in: box)
        for _ in 0..<3 { try press(kVK_Delete, "\u{7F}", in: box) }
        try type("Wi-Fi Bo", in: box)
        box.text.setSelectedRange(NSRange(location: 0, length: 0))
        box.text.setSelectedRange(NSRange(location: 12, length: 0))
        try type("b today", in: box)
        XCTAssertEqual(box.text.string, "ask Wi-Fi Bob today")

        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.rows.last?.doubts?.map(\.pasted), ["Wi-Fi Bob"])

        let again = mac.box()
        dictate("𠮷野, ask cloud", in: again)
        await again.consider(heard([(8, 13, "clod")]), on: 0, of: 0)
        try press(kVK_Tab, "\t", in: again)
        try type("Bob", in: again)
        dictate("by noon", in: again)
        try type(" sharp", in: again)
        again.text.setSelectedRange(NSRange(location: 0, length: 0))
        dictate("please", in: again)
        await again.consider(heard([(0, 6, "police")]), on: 0, of: 2)
        try press(kVK_Tab, "\t", in: again)
        try type("kindly", in: again)
        XCTAssertEqual(again.text.string, "kindly 𠮷野, ask Bob by noon sharp", "a letter that takes two places gets its space too")
        try press(kVK_Return, "\r", in: again)
        await wait { again.isPasted }
        XCTAssertEqual(mac.rows.map(\.after), ["ask Wi-Fi Bob today", "𠮷野, ask Bob", "by noon sharp", "kindly"])
        XCTAssertEqual(mac.rows.compactMap(\.doubts).map { $0.map(\.pasted) }, [["Wi-Fi Bob"], ["Bob"], ["kindly"]])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testALateOpinionWaitsForTheDictationThatHasJustBegun() async throws {
        let mac = Mac(), box = mac.box()
        dictate("restart the clod", in: box)
        box.listen()
        box.write("by noon")
        let opinion = heard([(12, 16, "cloud and more")]), late = Task { await box.consider(opinion, on: 0, of: 0) }
        try await Task.sleep(for: .milliseconds(150))
        box.write("by noon on")
        XCTAssertEqual(box.text.string, "restart the clod by noon on")
        box.settle("by noon on Friday", phrases: [.init(samples: 3, text: "by noon on Friday", candidates: [])],
                   audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]), began: Date(timeIntervalSince1970: 60))
        XCTAssertEqual(box.text.string, "restart the clod by noon on Friday")

        await late.value
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by noon on Friday")
        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["restart the clod by noon on Friday "])
        XCTAssertEqual(mac.rows.map(\.after), ["restart the clod", "by noon on Friday"])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    /// SplitMix64, so that a seed always gives the same steps.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    /// Dictates, types, selects, asks, answers, cancels and undoes at random, then presses Return.
    ///
    /// `MONKEY=0-5000` runs those seeds and prints every step before taking it, so the last one names a crash.
    @MainActor
    func testNoLetterIsLostInAnyOrderOfSteps() async throws {
        let asked = ProcessInfo.processInfo.environment["MONKEY"]?.split(separator: "-").compactMap { UInt64($0) }
        for seed in asked.map({ $0[0]..<$0[1] }) ?? 0..<300 {
            var dice = Dice(state: seed), steps: [String] = []
            func pick(_ most: Int) -> Int { Int.random(in: 0...most, using: &dice) }
            func some(_ most: Int) -> String {
                (0...pick(most)).map { _ in ["go", "home,", "Wi-Fi", "–", "so", "that", "café", "now."][pick(7)] }.joined(separator: " ")
            }

            let mac = Mac(), box = mac.box(), storage = box.text.textStorage!
            let word = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "\u{FFFC}"))
            var takes = 0, unheard: [(take: Int, phrase: Int, text: String)] = []
            mac.canPaste = false
            box.onCancelRecording = { box.abandon() }
            defer {
                box.close()
                try? FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
            }

            func log(_ step: String) {
                steps.append(step)
                if asked != nil { FileHandle.standardError.write(Data("\(seed): \(step)\n".utf8)) }
            }
            func check(_ holds: Bool, _ problem: @autoclosure () -> String) {
                if !holds { XCTFail("\(seed): \(problem()) after \(steps.joined(separator: " | ")), giving \(shown().debugDescription)") }
            }
            /// A copy, since the text view hands out the string it goes on changing.
            func shown() -> String { String(decoding: box.text.string.utf16, as: UTF16.self) }
            func finished() -> String { EditBox.unsent.first ?? "" }
            func letters(_ text: String) -> String { text.filter { !$0.isWhitespace } }
            func loose(_ text: String) -> Int { text.components(separatedBy: "  ").count + (text.hasPrefix(" ") ? 1 : 0) + (text.hasSuffix(" ") ? 1 : 0) }
            func selected() -> String {
                let words = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: box.text.selectedRange()))
                for (choice, index) in words.choices.reversed() { words.answer(choice, at: index, with: choice.guess) }
                return words.string
            }
            /// The words with every choice filled in, one of them with the given side.
            func words(in range: NSRange? = nil, _ one: Choice? = nil, _ side: Int = 0) -> [Substring] {
                let text = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range ?? NSRange(location: 0, length: storage.length)))
                for (choice, index) in text.choices.reversed() {
                    text.replaceCharacters(in: NSRange(location: index, length: 1), with: choice.doubt.asked[choice === one ? side : choice.guess])
                }
                return text.string.split { !$0.isLetter && !$0.isNumber }
            }

            func dictate() throws {
                let old = shown() as NSString, spot = box.text.selectedRange()
                box.listen()
                box.write("dra ft")
                box.takeKeyboard()
                if pick(4) == 0 {
                    let isInterrupted = pick(1) == 0
                    log(isInterrupted ? "cancel, and lose the keyboard" : "cancel")
                    try send(.keyDown, kVK_Escape, "\u{1B}", to: box)
                    if isInterrupted { box.resignKey() } else { try send(.keyUp, kVK_Escape, "\u{1B}", to: box) }
                    return check(shown() == old as String, "cancelling changed the text")
                }

                let phrases = (0...pick(1)).map { _ in some(2) }, said = phrases.joined(separator: " ")
                let before = old.substring(to: spot.location), after = old.substring(from: NSMaxRange(spot))
                log("dictate \(phrases) over \(spot)")
                for (index, text) in phrases.enumerated() { unheard.append((takes, index, text)) }
                takes += 1
                box.settle(said, phrases: phrases.map { .init(samples: 1, text: $0, candidates: []) }, audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]), began: .now)
                check(letters(shown()) == letters(before + said + after) && shown().hasPrefix(before) && shown().hasSuffix(after), "dictating lost letters")
                check(after.unicodeScalars.first.map(word.contains) != true || shown().hasSuffix(" " + after), "the new words touch the next one")
            }

            /// The places start and end at letters, as the engine reports them.
            func ask() async {
                let (take, phrase, text) = unheard.remove(at: pick(unheard.count - 1))
                var spans: [Range<Int>] = [], places: [(from: Int, to: Int, words: String)] = [], at = 0
                for word in text.split(separator: " ") {
                    let letters = word.trimmingCharacters(in: CharacterSet(charactersIn: ",.–")).unicodeScalars.count
                    if letters > 0 { spans.append(at..<at + letters) }
                    at += word.unicodeScalars.count + 1
                }
                var gap = 0
                while !spans.isEmpty {
                    let last = min(pick(2), spans.count - 1)
                    switch pick(4) {
                    case 0, 1: places.append((gap, gap, some(1)))
                    case 2, 3: places.append((spans[0].lowerBound, spans[last].upperBound, pick(1) == 0 ? "" : some(2)))
                    default: break
                    }
                    gap = spans[last].upperBound
                    spans.removeFirst(last + 1)
                }
                if pick(1) == 0 { places.append((gap, gap, some(1))) }

                log("ask \(places) about \(phrase) of \(take)")
                let before = finished(), old = selected(), isAtEnd = box.text.selectedRange().location == storage.length, known = storage.choices.map(\.choice)
                await box.consider(heard(places), on: phrase, of: take)
                check(finished() == before, "asking changed \(before.debugDescription) to \(finished().debugDescription)")
                check(selected() == old, "asking changed the selection from \(old.debugDescription) to \(selected().debugDescription)")
                check(!isAtEnd || box.text.selectedRange().location == storage.length, "the caret left the end")
                check(storage.answered.allSatisfy { !(storage.string as NSString).substring(with: $0.range).contains("\u{FFFC}") }, "a question counts as an answer")
                for (choice, index) in storage.choices where !known.contains(choice) && choice.place.length == 0 {
                    check(!storage.hasWord(at: index - 1) && !storage.hasWord(at: index + 1), "a missing word would touch another")
                }
            }

            func select() {
                // Half of them begin beside a question.
                let text = shown() as NSString, from = pick(1) == 0 ? pick(text.length) : storage.choices.randomElement(using: &dice).map { $0.index + pick(1) } ?? 0
                let length = pick(1) * pick(min(9, text.length - from))
                var range = from < text.length ? text.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: length)) : NSRange(location: from, length: 0)
                if length == 0 { range.length = 0 }
                log("select \(range)")
                box.text.setSelectedRange(range)
            }

            try dictate()
            for _ in 0...pick(16) where box.isOpen {
                let step = pick(13)
                if (6...7).contains(step) { select() }
                let old = shown() as NSString, spot = box.text.selectedRange()
                let isHeld = storage.choices.contains { spot == NSRange(location: $0.index, length: 1) }
                switch step {
                case 0 where takes < 3: try dictate()
                case 1...3 where !unheard.isEmpty: await ask()
                case 1...5: select()
                case 6...8:
                    let typed = ["a", " ", "  ", "-Fi", "👍", "e\u{301}", ", ", "–", "so"][pick(8)]
                    log("type \(typed.debugDescription)")
                    try type(typed, in: box)
                    check(isHeld || shown() == old.replacingCharacters(in: spot, with: typed), "typing changed other letters")
                case 9:
                    log("delete")
                    for _ in 0...pick(2) { try press(kVK_Delete, "\u{7F}", in: box) }
                case 10, 11:
                    guard let choice = storage.choices.map(\.choice).randomElement(using: &dice) else { continue }
                    let side = pick(1), expected = words(in: nil, choice, side), marked = words(in: spot, choice, side), before = finished()
                    log("answer \(choice.doubt.asked) with \(side)")
                    _ = box.text.onKey(.click(choice, side))
                    check(words() == expected, "answering gave \(words()) and not \(expected)")
                    check(isHeld || words(in: box.text.selectedRange()) == marked, "answering changed the selection from \(marked)")
                    check(!choice.doubt.asked[side].isEmpty || loose(finished()) <= loose(before), "answering left a space in \(finished().debugDescription)")
                case 12:
                    log("point")
                    box.view.string.point(at: CGFloat(pick(700)), at: Double(steps.count))
                default:
                    log("undo, redo, undo")
                    try press(kVK_ANSI_Z, "z", .command, in: box)
                    let undone = shown()
                    try press(kVK_ANSI_Z, "Z", [.command, .shift], in: box)
                    try press(kVK_ANSI_Z, "z", .command, in: box)
                    check(shown() == undone, "undoing twice gave something else")
                }
                // It has a place to play from wherever the caret is.
                _ = box.clip
            }

            guard box.isOpen, case let sent = finished(), !sent.isEmpty else { continue }
            log("return")
            try press(kVK_Return, "\r", in: box)
            check(mac.clipboard.string(forType: .string) == sent, "Return gave something else than \(sent.debugDescription)")
            let rows = mac.rows.prefix(takes)
            check(rows.count == takes, "\(rows.count) rows for \(takes) recordings")
            check(takes == 0 || rows.reduce(0) { $0 + letters($1.after).count } == letters(sent).count, "the rows hold other words than \(sent.debugDescription)")
            for row in rows {
                for doubt in row.doubts ?? [] {
                    var rest = letters(row.after)[...]
                    let isThere = letters(doubt.pasted).allSatisfy { letter in rest.firstIndex(of: letter).map { rest = rest[rest.index(after: $0)...] } != nil }
                    check(isThere, "the row \(row.after.debugDescription) lacks its answer \(doubt.pasted.debugDescription)")
                }
            }
            for row in rows {
                for doubt in row.doubts ?? [] where doubt.pastedAt.map({ row.after.unicodeScalars.dropFirst($0).starts(with: doubt.pasted.unicodeScalars) }) == false {
                    check(false, "\(doubt.pasted.debugDescription) isn't at \(doubt.pastedAt!) in \(row.after.debugDescription)")
                }
            }
        }
    }

    @MainActor
    func testAnAnswerIsSavedWithTheRecordingItsQuestionWasAbout() async throws {
        let mac = Mac(), box = mac.box()
        dictate("join Wi-Fi at home", in: box)
        dictate("tomorrow", in: box)
        await box.consider(heard([(5, 10, "why fight"), (18, 18, "now")]), on: 0, of: 0)
        await box.consider(heard([(0, 0, "by")]), on: 0, of: 1)
        XCTAssertEqual(box.text.string, "join \u{FFFC} at home \u{FFFC} \u{FFFC} tomorrow")
        try press(kVK_RightArrow, "\u{F703}", in: box)
        for _ in 0..<2 { try press(kVK_LeftArrow, "\u{F702}", in: box) }
        XCTAssertEqual(box.text.string, "join Wi-Fi at home now by tomorrow")

        box.text.setSelectedRange(NSRange(location: 7, length: 0))
        try type("-Fi", in: box)
        box.text.setSelectedRange(NSRange(location: 0, length: 0))
        try type("  👍 now ", in: box)
        try press(kVK_Return, "\r", in: box)
        await wait { box.isPasted }
        XCTAssertEqual(mac.pasted, ["  👍 now join Wi-Fi-Fi at home now by tomorrow "])
        let rows = mac.rows.prefix(2)
        XCTAssertEqual(rows.map(\.after), ["👍 now join Wi-Fi-Fi at home now", "by tomorrow"])
        XCTAssertEqual(rows.map { $0.doubts?.map(\.pasted) }, [["Wi-Fi", "now"], ["by"]])
        XCTAssertEqual(rows.map { $0.doubts?.map(\.pastedAt) }, [[nil, 28], [0]], "an answer in two pieces has no place")
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testAQuestionIsOnlyAboutTheWordsAsTheyWereDictated() async throws {
        for (words, selection, typed, place, left) in [
            ("so – that works", NSRange(location: 0, length: 5), "", (0, 9, "so this"), "that works"),
            ("we said so – that", NSRange(location: 10, length: 7), "", (8, 17, "this that"), "we said so"),
            ("say so – that", NSRange(location: 0, length: 0), "", (4, 13, "so and that"), "say so – that"),
            ("stop now – then go", NSRange(location: 0, length: 0), "", (5, 8, "new"), "stop \u{FFFC} – then go"),
            ("say so that we go", NSRange(location: 7, length: 0), "x ", (4, 11, "soda"), "say so x that we go"),
            ("stop the clod by noon", NSRange(location: 13, length: 0), " now", (9, 13, "cloud"), "stop the \u{FFFC} now by noon"),
            ("stop the clod by noon", NSRange(location: 9, length: 0), "x", (9, 13, "cloud"), "stop the xclod by noon"),
            ("stop the clod", NSRange(location: 13, length: 0), "s", (9, 13, "cloud"), "stop the clods"),
            ("cloud now", NSRange(location: 0, length: 0), "–", (0, 0, "the"), "–cloud now"),
            ("open BrightBox now", NSRange(location: 0, length: 0), "", (11, 14, "books"), "open Bright\u{FFFC} now"),
            ("open BrightBox now", NSRange(location: 0, length: 0), "", (11, 11, "the"), "open BrightBox now"),
            ("at home, now", NSRange(location: 0, length: 0), "", (7, 7, "by"), "at home \u{FFFC}, now"),
        ] {
            let box = Mac(saves: false).box()
            dictate(words, in: box)
            box.text.setSelectedRange(selection)
            if selection.length > 0 { try press(kVK_Delete, "\u{7F}", in: box) }
            try type(typed, in: box)
            box.text.setSelectedRange(NSRange(location: 0, length: 0))
            await box.consider(heard([place]), on: 0, of: 0)
            XCTAssertEqual(box.text.string, left)
            box.close()
        }
    }

    @MainActor
    func testAnAnswerIsOnlyItsOwnWords() async throws {
        let box = Mac(saves: false).box(), storage = box.text.textStorage!
        box.listen()
        box.takeKeyboard()
        box.settle("restart the clod now", phrases: ["restart the clod", "now"].map { .init(samples: 1, text: $0, candidates: []) },
                   audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]), began: .now)
        await box.consider(heard([(8, 11, ""), (12, 16, "cloud")]), on: 0, of: 0)
        box.text.setSelectedRange(NSRange(location: 9, length: 0))
        try type("s", in: box)
        for side in [1, 0] { _ = box.text.onKey(.click(try XCTUnwrap(storage.choices.first?.choice), side)) }
        XCTAssertEqual(box.text.string, "restart s clod now", "a word left out leaves the space before a typed letter")

        await box.consider(heard([(0, 0, "right")]), on: 1, of: 0)
        XCTAssertEqual(box.text.string, "restart s clod \u{FFFC} now")
        box.text.setSelectedRange(NSRange(location: 16, length: 0))
        try type("x", in: box)
        try press(kVK_Tab, "\t", in: box)
        try type("s", in: box)
        XCTAssertEqual(box.text.string, "restart s clod sx now")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        try type("Bob", in: box)
        XCTAssertEqual(box.text.string, "restart s clod \u{FFFC}Bob now")
        XCTAssertEqual(storage.answered.map { (box.text.string as NSString).substring(with: $0.range) }, ["clod"])

        for isHeld in [true, false] {
            try press(kVK_ANSI_Z, "z", .command, in: box)
            XCTAssertEqual(box.text.string, "restart s clod \u{FFFC} now")
            box.text.setSelectedRange(NSRange(location: 16, length: 0))
            if isHeld { try press(kVK_Tab, "\t", in: box) }
            try press(kVK_Delete, "\u{7F}", in: box)
            XCTAssertEqual(box.text.string, "restart s clod now", "a missing word takes its space along when it is deleted")
        }

        await box.consider(heard([(0, 0, "please"), (0, 7, "rest")]), on: 0, of: 0)
        box.text.setSelectedRange(NSRange(location: 0, length: 0))
        try type("Well,", in: box)
        _ = box.text.onKey(.click(try XCTUnwrap(storage.choices.first?.choice), 1))
        XCTAssertEqual(box.text.string, "Well, \u{FFFC} s clod now")
        box.close()
    }

    @MainActor
    func testReturnAndTypingNeverWaitForTheListeners() async throws {
        let mac = Mac(), box = mac.box()
        dictate("restart the clod by noon", in: box)
        box.text.setSelectedRange(NSRange(location: 20, length: 4))
        try type("one", in: box)
        await box.consider(heard([(12, 16, "cloud"), (20, 24, "nine")]), on: 0, of: 0)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by one", "noon was corrected before anyone asked about it")
        try type("!", in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by one!", "the caret stays where it was")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by noon", "undoing what was typed doesn't take back the question")
        XCTAssertEqual(box.text.selectedRange(), NSRange(location: 17, length: 4), "and selects noon again, where it is now")

        let here = NSRange(location: NSNotFound, length: 0)
        box.text.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: here)
        box.text.insertText("é", replacementRange: here)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by é")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by noon", "an accent can be undone too")

        box.text.setSelectedRange(NSRange(location: 13, length: 0))
        box.text.transpose(nil)
        XCTAssertEqual(box.text.textStorage?.choices.count, 1, "⌃T would have lost the question")
        box.text.setSelectedRange(NSRange(location: 12, length: 0))
        box.text.deleteToEndOfParagraph(nil)
        box.text.yank(nil)
        XCTAssertEqual(box.text.string, "restart the  by noon", "⌃Y brings back letters only")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by noon")
        box.text.insertText("t\u{FFFC}en", replacementRange: NSRange(location: 17, length: 4))
        XCTAssertEqual(box.text.string, "restart the \u{FFFC} by ten", "copied text can hold the mark of a picture")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        box.text.selectAll(nil)
        XCTAssertTrue(box.text.writeSelection(to: mac.clipboard, types: box.text.writablePasteboardTypes))
        XCTAssertEqual(mac.clipboard.string(forType: .string), "restart the clod by noon", "copied words are the ones Return would paste")

        box.text.setSelectedRange(NSRange(location: 2, length: 0))
        _ = box.text.onKey(.click(try XCTUnwrap(box.text.textStorage?.choices.first?.choice), 1))
        box.text.setSelectedRange(NSRange(location: 25, length: 0))
        await box.consider(heard([(0, 7, "rest")]), on: 0, of: 0)
        XCTAssertEqual(box.text.string, "\u{FFFC} the cloud by noon")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(box.text.string, "\u{FFFC} the \u{FFFC} by noon", "the caret was in that word before")
        try press(kVK_Escape, "\u{1B}", in: box)

        let late = mac.box()
        dictate("bring a coat", in: late)
        try press(kVK_Return, "\r", in: late)
        await late.consider(heard([(8, 12, "goat")]), on: 0, of: 0)
        XCTAssertEqual(mac.rows.last?.wrote, "bring a coat")
        XCTAssertEqual(mac.rows.last?.phrases[0].heard, ["whisper": "heard again"])
        XCTAssertNil(mac.rows.last?.doubts, "nobody saw them")
        await wait { late.isPasted }
        XCTAssertEqual(mac.pasted, ["bring a coat "])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testAFixedSpellingCanBeKeptButARealWordNever() async throws {
        let mac = Mac(saves: false), box = mac.box()
        var list = "Opencode\nZellij"
        box.editWords = { change in
            defer { list = change(list) }
            return list
        }
        dictate("ask open code to win", in: box)
        for _ in 0..<3 { try press(kVK_Delete, "\u{7F}", in: box) }
        try type("Win", in: box)
        try await Task.sleep(for: .milliseconds(600))
        try press(kVK_ANSI_D, "d", .command, in: box)
        XCTAssertEqual(list, "Opencode\nZellij")

        box.text.setSelectedRange(NSRange(location: 4, length: 9))
        try type("OpenCode", in: box)
        try await Task.sleep(for: .milliseconds(600))
        try press(kVK_ANSI_D, "d", .command, in: box)
        XCTAssertEqual(list, "OpenCode\nZellij")
        list = "OpenCode\nQuill\nZellij"
        try type("s", in: box)
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(list, "OpenCode\nQuill\nZellij", "only the typing is undone")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(list, "Opencode\nQuill\nZellij", "a name added in Settings meanwhile stays")
        XCTAssertEqual(box.text.string, "ask OpenCode to Win")
        for _ in 0..<2 { try press(kVK_ANSI_Z, "Z", [.command, .shift], in: box) }
        XCTAssertEqual(box.text.string, "ask OpenCodes to Win")
        XCTAssertEqual(list, "OpenCode\nQuill\nZellij")
        list = "Quill\nZellij"
        for _ in 0..<2 { try press(kVK_ANSI_Z, "z", .command, in: box) }
        XCTAssertEqual(list, "Quill\nZellij", "a name removed in Settings stays away, and so does its old spelling")
        list = "Opencode\nZellij"
        box.close()

        let asked = mac.box()
        asked.editWords = box.editWords
        dictate("ask open code", in: asked)
        await asked.consider(heard([(4, 13, "OpenCode")]), on: 0, of: 0)
        try press(kVK_RightArrow, "\u{F703}", in: asked)
        try await Task.sleep(for: .milliseconds(600))
        try press(kVK_ANSI_D, "d", .command, in: asked)
        XCTAssertEqual(list, "OpenCode\nZellij", "an answer counts as fixing it by hand")
        list = "Zellij"
        asked.text.setSelectedRange(NSRange(location: 0, length: 0))
        try type("so ", in: asked)
        try await Task.sleep(for: .milliseconds(600))
        try press(kVK_ANSI_D, "d", .command, in: asked)
        XCTAssertEqual(list, "Zellij", "nobody is asked twice")
        asked.close()
    }

    @MainActor
    func testEscInOneBoxCancelsTheRecordingInAnother() throws {
        let mac = Mac(saves: false), first = mac.box(), second = mac.box()
        dictate("see you at noon", in: first)
        second.listen()
        second.write("bring a")
        second.onCancelRecording = { second.abandon() }
        try press(kVK_Escape, "\u{1B}", in: first)
        XCTAssertEqual(EditBox.onScreen, [first])
        try press(kVK_Escape, "\u{1B}", in: first)
        XCTAssertEqual(EditBox.onScreen, [])
    }

    @MainActor
    func testAFailedPasteAndTheNextDictationBothStayInSight() async throws {
        let mac = Mac(saves: false), first = mac.box(), second = mac.box()
        mac.isSecure = true
        dictate("see you at noon", in: first)
        try press(kVK_Return, "\r", in: first)
        dictate("bring a coat", in: second)
        await wait { first.isOpen }
        XCTAssertEqual(EditBox.onScreen, [second, first])
        XCTAssertFalse(first.frame.intersects(second.frame))
        first.close()
        second.close()
    }

    @MainActor
    func testWordsLeftByAStoppedEngineWaitToBeRead() async throws {
        let mac = Mac(saves: false), box = mac.box()
        box.listen()
        box.write("see you at")
        box.takeKeyboard()
        try press(kVK_Return, "\r", in: box)
        box.settle("see you at", phrases: [], audio: .init(name: "Desk Mic", samples: [0, 0.5]), began: .now, problem: "Transcription stopped early.")
        XCTAssertTrue(box.isOpen)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(mac.pasted, [])
        try type(" noon", in: box)
        try press(kVK_Return, "\r", in: box)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["see you at noon "])
    }

    @MainActor
    func testAfterAFailedPasteReturnPastesAndCopyIsStillThere() async throws {
        let mac = Mac(saves: false), box = mac.box(), finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        for block in [{ mac.isSecure = true }, { mac.frontApp = finder }] {
            dictate("see you at noon", in: box)
            block()
            try press(kVK_Return, "\r", in: box)
            XCTAssertFalse(box.isOpen)
            await wait { box.isOpen }
            XCTAssertEqual(mac.shown.last, true)
            XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")
            mac.isSecure = false

            let pasted = mac.pasted.count
            try press(kVK_Return, "\r", in: box)
            await wait { mac.pasted.count > pasted }
            XCTAssertEqual(mac.pasted.last, box.text.string + " ")
            mac.frontApp = .current
        }

        await wait { mac.clipboard.string(forType: .string) == "copied before" }
        box.reopen()
        try press(kVK_ANSI_C, "c", .command, in: box)
        XCTAssertTrue(box.isOpen, "without a selection there is nothing to copy")
        mac.isSecure = true
        try press(kVK_Return, "\r", in: box)
        await wait { box.isOpen }
        try press(kVK_ANSI_C, "c", .command, in: box)
        XCTAssertFalse(box.isOpen)
        XCTAssertEqual(mac.clipboard.string(forType: .string), box.text.string)
    }

    @MainActor
    func testWordsWithoutABoxAreOnlyPastedWhereTheyMayBe() async {
        let mac = Mac(), app = mac.frontApp, untouched = mac.clipboard.changeCount
        func paste(while isWanted: Bool = true) async -> PasteOffer.Outcome {
            await withCheckedContinuation { result in
                PasteOffer.paste("see you at noon", into: app, in: mac.surroundings, while: { isWanted }) { result.resume(returning: $0) }
            }
        }

        mac.frontApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        var outcome = await paste()
        XCTAssertEqual(outcome, .otherApp)
        mac.frontApp = app
        mac.isSecure = true
        outcome = await paste()
        XCTAssertEqual(outcome, .secure)
        mac.isSecure = false
        mac.canPaste = false
        outcome = await paste()
        XCTAssertEqual(outcome, .unsent)
        mac.canPaste = true
        outcome = await paste(while: false)
        XCTAssertEqual(outcome, .unsent)
        XCTAssertEqual(mac.clipboard.changeCount, untouched)

        outcome = await paste()
        XCTAssertEqual(outcome, .taken)
        XCTAssertEqual(mac.pasted, ["see you at noon "])
        await PasteOffer.latest?.value
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before")

        mac.takesPastes = false
        outcome = await paste()
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(mac.clipboard.string(forType: .string), "copied before", "the words can't land any more")
    }

    @MainActor
    func testWithoutPermissionToPasteReturnCopies() throws {
        let mac = Mac(saves: false), box = mac.box()
        mac.canPaste = false
        dictate("see you at noon", in: box)
        try press(kVK_Return, "\r", in: box)
        XCTAssertFalse(box.isOpen)
        XCTAssertEqual(mac.clipboard.string(forType: .string), "see you at noon")
    }

    @MainActor
    func testEscSavesNothingAndTheWordsCanStillBeReopened() async throws {
        let mac = Mac(), box = mac.box()
        dictate("never mind", in: box)
        try press(kVK_Escape, "\u{1B}", in: box)
        XCTAssertFalse(box.isOpen)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(mac.pasted, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.folder.path))

        mac.saves = false
        box.reopen()
        try press(kVK_Return, "\r", in: box)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["never mind "])
    }

    @MainActor
    func testKeysChangeNothingWhileTheBoxListens() throws {
        let box = Mac(saves: false).box()
        dictate("see you at noon.", in: box)
        box.listen()
        box.write("And bring")
        try type("x", in: box)
        box.write("and bring bread")
        XCTAssertEqual(box.text.string, "see you at noon. and bring bread")
        box.close()
    }

    @MainActor
    func testWordsThatNeverHadABoxAreKeptUntilTheyHaveBeenSeen() async throws {
        let mac = Mac(), box = mac.box()
        box.keep("bring a coat", pastedInto: "Notes")
        XCTAssertTrue(box.isPasted)
        XCTAssertFalse(box.isWaiting, "the next words can have a box of their own")

        let other = mac.box()
        other.keep("see you at noon")
        XCTAssertTrue(other.isWaiting)
        other.keep("bring a coat", pastedInto: "Notes")
        XCTAssertTrue(other.isWaiting)
        XCTAssertFalse(other.isPasted)
        XCTAssertEqual(mac.shown, [])

        other.reopen()
        XCTAssertFalse(other.isWaiting)
        try press(kVK_Return, "\r", in: other)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["see you at noon "], "nothing that has arrived is pasted again")
        XCTAssertEqual(mac.rows.count, 0, "there is no recording to save with them")
    }

    @MainActor
    func testTheBeadStaysAfterTheWordsWhenQuestionsMoveThem() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Needs a display for the bead.")
        let mac = Mac(saves: false), box = mac.box(), bar = RecordingBar(), words = "see you at noon"
        box.onBead = { bar.cue($0, from: box) }
        defer { box.close() }
        box.listen()
        bar.listen(handsFree: false, in: box)
        bar.processing()
        box.settle(words, phrases: [.init(samples: 3, text: words, candidates: [])], audio: .init(name: "Desk Mic", samples: [0, 0.5, -1]), began: .now)
        bar.follow()
        let before = bar.indicator.sim.rest

        await box.consider(heard([(11, 15, "nine")]), on: 0, of: 0)
        let after = bar.indicator.sim.rest
        XCTAssertNotEqual(after, before)
        XCTAssertEqual(NSPoint(x: after.x, y: after.y), box.beadPlace.center)
    }

    @MainActor
    func testDictatingAgainAddsAtTheCursorAndIsSavedOnItsOwn() async throws {
        let mac = Mac(), box = mac.box()
        dictate("Buy milk today.", in: box)
        box.text.setSelectedRange(NSRange(location: 8, length: 0))

        // Esc drops a second recording and nothing else.
        box.onCancelRecording = { box.abandon() }
        box.listen()
        box.write("and")
        XCTAssertEqual(box.text.string, "Buy milk and today.")
        try press(kVK_Escape, "\u{1B}", in: box)
        XCTAssertEqual(box.text.string, "Buy milk today.")
        XCTAssertTrue(box.isOpen)

        // Return before the final words waits for them.
        box.onFinishRecording = {
            box.settle("and bred", phrases: [.init(samples: 2, text: "and bred", candidates: [])], audio: .init(name: "Desk Mic", samples: [1, 1]),
                       began: .now, textAfter: 0.4)
        }
        box.text.setSelectedRange(NSRange(location: 8, length: 0))
        box.listen()
        box.write("and")
        try press(kVK_Return, "\r", in: box)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["Buy milk and bred today. "])
        XCTAssertEqual(mac.rows.map(\.after), ["Buy milk today.", "and bred"])
        XCTAssertEqual(mac.rows.map(\.textAfter), [nil, 0.4])
        XCTAssertEqual(Set(mac.rows.map(\.box)).count, 1)

        await wait { box.isPasted }
        box.reopen()
        box.text.setSelectedRange(NSRange(location: 16, length: 0))
        try type("a", in: box)
        try press(kVK_Return, "\r", in: box)
        XCTAssertEqual(mac.rows.suffix(2).map(\.after), ["Buy milk today.", "and bread"])
        XCTAssertEqual(Set(mac.rows.map(\.id)).count, 2, "a correction replaces what was saved")
        await wait { mac.pasted.count == 2 }
        XCTAssertEqual(mac.pasted.last, "Buy milk and bread today. ")
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testWordsThatCannotBeSavedAreKeptAndCanBePasted() async throws {
        let mac = Mac(), box = mac.box()
        try FileManager.default.createDirectory(at: mac.folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: mac.folder)
        dictate("keep this", in: box)
        try press(kVK_Return, "\r", in: box)
        XCTAssertTrue(box.isOpen)
        XCTAssertEqual(box.text.string, "keep this")
        try press(kVK_Return, "\r", in: box)
        await wait { !mac.pasted.isEmpty }
        XCTAssertEqual(mac.pasted, ["keep this "])
        try FileManager.default.removeItem(at: mac.folder.deletingLastPathComponent())
    }

    @MainActor
    func testTheBoxGrowsUpwardByWholeLinesUntilItFillsMostOfTheScreen() throws {
        let mac = Mac(saves: false), box = mac.box()
        dictate("Hello.", in: box)
        let short = box.frame, screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.intersects(short) }?.visibleFrame)
        XCTAssertEqual(short.height, 134)
        XCTAssertEqual(short.minY, screen.minY + 14)

        box.listen()
        box.write(Array(repeating: "word", count: 40).joined(separator: " "))
        XCTAssertEqual(box.frame.minY, short.minY)
        XCTAssertGreaterThan(box.frame.height, short.height)
        XCTAssertEqual((box.frame.height - short.height).truncatingRemainder(dividingBy: 28), 0)

        box.write(Array(repeating: "word", count: 3_000).joined(separator: " "))
        XCTAssertLessThanOrEqual(box.frame.height, screen.height * 0.6)
        XCTAssertGreaterThan(box.frame.height, screen.height * 0.6 - 28)
        XCTAssertEqual(box.view.scroll.contentView.bounds.maxY, box.text.frame.height, accuracy: 1, "the latest words are in view")
        XCTAssertTrue(box.frame.contains(box.beadPlace.center))
        box.close()
    }

    @MainActor
    func testListeningBackIsAboutTheChoiceOrStartsJustBeforeTheCaret() async throws {
        // Two seconds of speech, five of silence, then two more of speech.
        let speech = [Float](repeating: 0.5, count: 2 * sampleRate), pause = [Float](repeating: 0, count: 5 * sampleRate)
        let samples = speech + pause + speech
        let box = Mac().box()
        dictate("one two six ten", samples: samples, in: box)
        XCTAssertEqual(try XCTUnwrap(box.clip).lowerBound, 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(box.clip).upperBound, 9)
        box.text.setSelectedRange(NSRange(location: 10, length: 0))
        XCTAssertEqual(try XCTUnwrap(box.clip).lowerBound, 6.5, accuracy: 0.1)
        box.close()

        let other = Mac().box()
        dictate("one two six ten", samples: samples, in: other)
        await other.consider(heard([(0, 3, "won")]), on: 0, of: 0)
        XCTAssertEqual(try XCTUnwrap(other.clip).upperBound, 2.5, accuracy: 0.1, "the choice and the word after it")
        other.close()
    }

    /// What lights up while the pointer crosses the whole string without stopping.
    @MainActor
    private func sweep(_ box: EditBox) -> [String] {
        let string = box.view.string
        var lit: [String] = []
        for x in Int(Look.inset)..<Int(string.bounds.width - Look.inset) {
            string.point(at: CGFloat(x), at: 0)
            guard let range = box.text.lights.last?.range else { continue }
            let words = (box.text.string as NSString).substring(with: range)
            if words != lit.last { lit.append(words) }
        }
        string.letGo()
        XCTAssertTrue(box.text.lights.isEmpty)
        return lit
    }

    @MainActor
    func testEveryBeadLightsItsWordsWhereverTheyStandNow() async throws {
        let box = Mac().box(), samples = [Float](repeating: 0.5, count: 3 * sampleRate)
        box.listen()
        box.write("see you")
        XCTAssertEqual(box.view.string.beats.count, 2, "each word gets its bead as it arrives")
        XCTAssertEqual(sweep(box), [], "nothing can be pointed at yet")
        box.takeKeyboard()
        box.settle("see you at noon on Friday.", phrases: [.init(samples: samples.count, text: "see you at noon on Friday.", candidates: [])],
                   audio: .init(name: "Desk Mic", samples: samples), began: .now)
        XCTAssertEqual(sweep(box), ["see", "you", "at", "noon", "on", "Friday."])

        await box.consider(heard([(11, 15, "nine"), (16, 18, "")]), on: 0, of: 0)
        XCTAssertEqual(sweep(box), ["see", "you", "at", "\u{FFFC}", "Friday."], "two choices in a row look the same here")
        try press(kVK_LeftArrow, "\u{F702}", in: box)
        try press(kVK_RightArrow, "\u{F703}", in: box)
        XCTAssertEqual(box.text.string, "see you at nine Friday.")
        box.text.setSelectedRange(NSRange(location: 0, length: 0))
        try type("I’ll ", in: box)
        box.text.setSelectedRange(NSRange(location: 13, length: 0))
        try type("all ", in: box)
        XCTAssertEqual(box.text.string, "I’ll see you all at nine Friday.")
        XCTAssertEqual(sweep(box), ["see", "you", "at", "nine", "", "Friday."], "typed words have no bead, and a word left out keeps its place")
        try press(kVK_ANSI_Z, "z", .command, in: box)
        XCTAssertEqual(sweep(box), ["see", "you", "at", "nine", "", "Friday."])
        box.close()
    }

    @MainActor
    func testCaptureBox() throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALFLOW_CAPTURES"] else {
            throw XCTSkip("Set LOCALFLOW_CAPTURES to render the box.")
        }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let sentence = "I moved the meeting to Thursday, so could you send everyone the new time and book the small room? "
        let words = ["listening": "I moved the meeting to", "line": "I moved the meeting to Thursday.", "long": String(repeating: sentence, count: 30),
                     "failed": String(repeating: sentence, count: 2)]
        for (name, words) in words {
            for dark in [false, true] {
                let mac = Mac(saves: false)
                mac.frontApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
                let box = mac.box()
                box.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                if name == "listening" {
                    box.listen()
                    box.write(words)
                } else {
                    dictate(words, in: box)
                }
                if name == "failed" {
                    mac.isSecure = true
                    try press(kVK_Return, "\r", in: box)
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
                }

                let view = try XCTUnwrap(box.contentView)
                view.layoutSubtreeIfNeeded()
                let size = view.bounds.size
                let rep = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = size
                view.cacheDisplay(in: view.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: folder.appending(path: "box-\(name)-\(dark ? "dark" : "light").png"))
                box.close()
            }
        }
    }
}
