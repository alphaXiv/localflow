import AppKit
import SwiftUI
import XCTest
@testable import LocalFlow

private extension MarkSim {
    /// Steps display frames, as the indicator does.
    mutating func run(_ seconds: Double) {
        for _ in 0..<Int((seconds * 120).rounded()) { advance(by: 1.0 / 120) }
    }
}

final class RecordingBarTests: XCTestCase {
    /// A bead resting at the origin, one point per bead unit.
    private func listening(reduced: Bool = false) -> MarkSim {
        var sim = MarkSim(reduced: reduced)
        sim.begin(at: V2(0, 0), stem: V2(-14, 0), unit: 1)
        sim.run(1)
        return sim
    }

    /// Premultiplied BGRA pixels of the 48 pt square around the origin at 2x, top row first.
    @MainActor
    private func pixels(_ sim: MarkSim) throws -> [UInt8] {
        let image = try XCTUnwrap(DictationIndicator.image(MarkShader(pose: sim.pose, dark: false), note: "", noteSize: 11,
                                                           origin: V2(-24, -24), width: 96, height: 96, scale: 2))
        return [UInt8](try XCTUnwrap(image.dataProvider?.data) as Data)
    }

    @MainActor
    func testBeadBecomesAnHourglassThenACheck() throws {
        var sim = listening()
        let recording = try pixels(sim)
        func alpha(x: Int, y: Int, in image: [UInt8]) -> UInt8 { image[(y * 96 + x) * 4 + 3] }
        XCTAssertEqual(alpha(x: 34, y: 48, in: recording), 255)

        sim.release(pressed: false)
        sim.run(0.6)
        let glass = try pixels(sim)
        XCTAssertNotEqual(glass, recording)
        XCTAssertEqual(alpha(x: 34, y: 48, in: glass), 0, "the waist leaves clear space beside it")
        XCTAssertEqual(alpha(x: 40, y: 31, in: glass), 255, "the end cap is solid")

        sim.complete()
        sim.run(0.3)
        let check = try pixels(sim)
        XCTAssertNotEqual(check, glass)
        XCTAssertNotEqual(check, recording)
        XCTAssertEqual(alpha(x: 34, y: 48, in: check), 255)

        sim.run(1)
        XCTAssertEqual(sim.phase, .hidden)
    }

    func testBeadSlidesToANewWordWithoutOvershootingOntoAWrappedLine() {
        var sim = listening()
        sim.follow(V2(60, 0), stem: V2(-14, 0), unit: 1)
        sim.advance(by: 1.0 / 60)
        XCTAssertGreaterThan(sim.pose.center.x, 10)
        XCTAssertLessThan(sim.pose.center.x, 60)
        sim.run(1)
        XCTAssertEqual(sim.pose.center.x, 60, accuracy: 0.1)

        sim.follow(V2(-200, -20), stem: V2(-14, 0), unit: 1)
        for _ in 0..<120 {
            sim.advance(by: 1.0 / 120)
            XCTAssertGreaterThan(sim.pose.center.x, -200.5)
        }
        XCTAssertEqual(sim.pose.center.x, -200, accuracy: 0.5)
        XCTAssertEqual(sim.pose.center.y, -20, accuracy: 0.5)
    }

    func testReduceMotionMovesTheBeadAtOnce() {
        var sim = listening(reduced: true)
        XCTAssertEqual(sim.pose.scale, 1, accuracy: 0.06)
        sim.follow(V2(60, -20), stem: V2(-14, 0), unit: 1)
        sim.advance(by: 1.0 / 60)
        XCTAssertEqual(sim.pose.center, V2(60, -20))
        XCTAssertEqual(sim.pose.stretch, 0)

        sim.cancel()
        sim.run(0.2)
        XCTAssertEqual(sim.pose.center, V2(60, -20))
        XCTAssertLessThan(sim.pose.opacity, 1)
    }

    func testANoticeBringsTheBeadBackAndKeepsItsNoteOnTheDisplay() {
        var sim = listening()
        sim.cancel()
        sim.run(1)
        XCTAssertEqual(sim.phase, .hidden)

        sim.notice(width: 120, within: 100)
        sim.run(1)
        let pose = sim.pose
        XCTAssertTrue(pose.visible)
        XCTAssertFalse(pose.controls)
        XCTAssertEqual(pose.tray, 1, accuracy: 0.05)
        XCTAssertLessThanOrEqual(pose.center.x + pose.trayEnd, 100)

        sim.run(2)
        XCTAssertEqual(sim.phase, .hidden)
    }

    @MainActor
    func testIndicatorStaysWithTheCaretOnItsOwnDisplay() throws {
        let screens = [NSRect(x: -900, y: 0, width: 900, height: 600), NSRect(x: 0, y: 0, width: 800, height: 600)]
        var caret = NSRect(x: -420, y: 270, width: 0, height: 17)
        let place = try XCTUnwrap(DictationIndicator.place(after: caret, screens: screens))
        XCTAssertGreaterThan(place.center.x - 9 * place.unit, caret.maxX)
        XCTAssertGreaterThan(place.center.y, caret.midY)
        XCTAssertEqual(place.center.x + place.stem.dx, caret.maxX)
        caret.size.height = 26
        let tall = try XCTUnwrap(DictationIndicator.place(after: caret, screens: screens))
        XCTAssertGreaterThan(tall.unit, place.unit)
        caret.origin.y = 574
        XCTAssertNil(DictationIndicator.place(after: caret, screens: screens))
        caret.origin = NSPoint(x: -1, y: 270)
        XCTAssertNil(DictationIndicator.place(after: caret, screens: screens))
    }

    @MainActor
    func testIndicatorClearsTheFollowingTextWhenDictatingInTheMiddle() throws {
        let screen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let caret = NSRect(x: 230, y: 360, width: 0, height: 20)
        let place = try XCTUnwrap(DictationIndicator.place(after: caret, atEnd: false, screens: [screen]))
        XCTAssertEqual(place.center.x, caret.maxX)
        XCTAssertGreaterThan(place.center.y - 12 * place.unit, caret.maxY)
        XCTAssertEqual(place.center.y + place.stem.dy, caret.maxY)
    }

    @MainActor
    func testHandsFreeNeedsRoomForItsButtonsBesideTheCaret() throws {
        let screen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let caret = NSRect(x: 760, y: 300, width: 0, height: 20)
        XCTAssertNotNil(DictationIndicator.place(after: caret, screens: [screen]))
        XCTAssertNil(DictationIndicator.place(after: caret, reach: MarkSim.controlsEnd, screens: [screen]))
    }

    /// Runs the panels through `seconds` of display frames.
    @MainActor
    private func run(_ indicator: DictationIndicator, with bar: RecordingBar? = nil, _ seconds: Double) {
        let start = CACurrentMediaTime()
        for frame in 1...Int((seconds * 120).rounded()) {
            indicator.step(to: start + Double(frame) / 120)
            bar?.step(to: start + Double(frame) / 120)
        }
    }

    @MainActor
    func testHandsFreeControlsComeOutUnderThePointerAndWorkWithoutTakingFocus() throws {
        _ = NSApplication.shared
        let indicator = DictationIndicator()
        let controls = indicator.controls
        var actions = [String]()
        indicator.onCancel = { actions.append("cancel") }
        indicator.onFinish = { actions.append("finish") }
        XCTAssertFalse(indicator.canBecomeKey)
        XCTAssertTrue(indicator.ignoresMouseEvents)
        XCTAssertFalse(controls.canBecomeKey)
        XCTAssertFalse(controls.ignoresMouseEvents)
        XCTAssertEqual([controls.cancel, controls.finish].map { $0.accessibilityLabel() }, ["Cancel", "Finish"])

        let bead = NSRect(x: 388, y: 288, width: 24, height: 24)
        indicator.begin(at: DictationIndicator.Place(center: NSPoint(x: 400, y: 300), stem: CGVector(dx: -14, dy: 0), unit: 1),
                        handsFree: true, reduced: false)
        defer { indicator.dismiss() }
        run(indicator, 0.6)
        XCTAssertEqual(controls.frame, bead, "only the bead takes the pointer until it arrives")
        XCTAssertEqual(indicator.sim.pose.tray, 0)

        let content = try XCTUnwrap(controls.contentView)
        func inside(_ screen: NSPoint) -> NSPoint {
            NSPoint(x: screen.x - controls.frame.minX, y: screen.y - controls.frame.minY)
        }
        func move(to screen: NSPoint) throws {
            content.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: inside(screen), modifierFlags: [], timestamp: 0,
                windowNumber: controls.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        }
        func crossing(_ type: NSEvent.EventType, at screen: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(
                with: type, location: inside(screen), modifierFlags: [], timestamp: 0,
                windowNumber: controls.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        }

        let finish = NSPoint(x: 445, y: 300)
        XCTAssertFalse(content.hitTest(inside(NSPoint(x: 400, y: 300))) is NSButton)
        content.mouseEntered(with: try crossing(.mouseEntered, at: NSPoint(x: 400, y: 300)))
        XCTAssertEqual(controls.hover, .bead)
        XCTAssertTrue(controls.frame.contains(bead))
        XCTAssertTrue(controls.frame.contains(finish))
        run(indicator, 0.6)
        XCTAssertEqual(indicator.sim.pose.tray, 1, accuracy: 0.02)

        try move(to: NSPoint(x: 425, y: 300))
        XCTAssertEqual(controls.hover, .cancel)
        try move(to: finish)
        XCTAssertEqual(controls.hover, .finish)
        for (point, button) in [(NSPoint(x: 425, y: 300), controls.cancel), (finish, controls.finish)] {
            let hit = try XCTUnwrap(content.hitTest(inside(point)) as? NSButton)
            XCTAssertIdentical(hit, button)
            XCTAssertGreaterThanOrEqual(hit.frame.height, 24)
            hit.performClick(nil)
        }
        XCTAssertEqual(actions, ["cancel", "finish"])

        content.mouseExited(with: try crossing(.mouseExited, at: NSPoint(x: 500, y: 340)))
        XCTAssertNil(controls.hover)
        XCTAssertEqual(controls.frame, bead)
        run(indicator, 0.6)
        XCTAssertEqual(indicator.sim.pose.tray, 0, accuracy: 0.02)
    }

    @MainActor
    private func host(_ card: TranscriptCard, at origin: NSPoint = NSPoint(x: 200, y: 200)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: origin, size: card.frame.size), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.contentView = card
        return window
    }

    /// Where the last glyph ends on screen right now.
    @MainActor
    private func textEnd(of card: TranscriptCard) throws -> NSRect {
        let text = card.transcript
        let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        let last = layout.boundingRect(forGlyphRange: NSRange(location: layout.numberOfGlyphs - 1, length: 1), in: container)
        return try XCTUnwrap(card.window).convertToScreen(
            text.convert(NSRect(x: last.maxX, y: last.minY, width: 0, height: last.height), to: nil))
    }

    @MainActor
    func testCardGrowsWithItsDraftThenScrollsWhileTheBeadKeepsItsLine() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.isEmpty, "Needs a display for the card.")
        func lines(_ count: Int) -> String { (1...count).map { "Line \($0)" }.joined(separator: "\n") }
        let bar = RecordingBar()
        bar.listen(handsFree: false, at: nil)
        defer { bar.hide() }
        run(bar.indicator, with: bar, 0.5)
        let opened = bar.frame
        let card = try XCTUnwrap(bar.contentView as? TranscriptCard)

        bar.draft(lines(4), typed: false)
        run(bar.indicator, with: bar, 0.5)
        XCTAssertEqual(bar.frame, opened)
        let lastLine = bar.indicator.sim.rest.y

        bar.draft(lines(6), typed: false)
        run(bar.indicator, with: bar, 1.0 / 60)
        XCTAssertGreaterThan(bar.frame.height, opened.height, "the card eases taller")
        XCTAssertLessThan(bar.frame.height, opened.height + 34)
        run(bar.indicator, with: bar, 0.8)
        XCTAssertEqual(bar.frame.height, opened.height + 34)
        XCTAssertEqual(bar.frame.minY, opened.minY)
        XCTAssertEqual(bar.indicator.sim.rest.y, lastLine)
        XCTAssertEqual(try textEnd(of: card).minY, try XCTUnwrap(card.caret).minY, accuracy: 0.5)

        bar.draft(lines(40), typed: false)
        run(bar.indicator, with: bar, 1.5)
        let clip = try XCTUnwrap(card.transcript.enclosingScrollView).contentView
        XCTAssertEqual(bar.frame.height, opened.height * 2.5, accuracy: 4)
        XCTAssertEqual(clip.bounds.maxY, card.transcript.frame.height, accuracy: 0.5)
        XCTAssertEqual(bar.indicator.sim.rest.y, lastLine)
        XCTAssertEqual(try textEnd(of: card).minY, try XCTUnwrap(card.caret).minY, accuracy: 0.5)
    }

    @MainActor
    func testCardGrowsItsButtonsAroundTextThatStaysPut() throws {
        _ = NSApplication.shared
        let text = "I moved the meeting to Thursday. Could you send everyone the new time?"
        let card = TranscriptCard(handsFree: false)
        let window = host(card)
        card.update(text)
        let before = try textEnd(of: card)
        XCTAssertEqual(try XCTUnwrap(card.caret), before)
        XCTAssertTrue(card.live)

        card.offer(text, reason: "LocalFlow couldn’t access a text field. Copy your text to paste it yourself.")
        XCTAssertFalse(card.live)
        var frame = window.frame.offsetBy(dx: 0, dy: -TranscriptCard.liveInset)
        frame.size.height = card.height
        window.setFrame(frame, display: false)
        XCTAssertEqual(try textEnd(of: card), before)

        let buttons = card.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.map(\.title).sorted(), ["Copy", "Discard"])
        for button in buttons {
            XCTAssertFalse(button.isHidden)
            XCTAssertEqual(button.alphaValue, 1)
            XCTAssertTrue(card.bounds.contains(button.frame))
        }
    }

    @MainActor
    func testDictationWithoutAFieldOpensACardWithTheBeadAfterItsWords() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.isEmpty, "Needs a display for the card.")
        let bar = RecordingBar()
        bar.listen(handsFree: true, at: nil)
        XCTAssertTrue(bar.isVisible)
        XCTAssertTrue(bar.ignoresMouseEvents)
        XCTAssertTrue(bar.indicator.isActive)
        XCTAssertTrue(bar.frame.contains(bar.indicator.controls.frame))
        let live = bar.frame
        let empty = bar.indicator.sim.rest

        let text = String(repeating: "This is a long dictation. ", count: 12) + "Last line."
        bar.draft(text, typed: false)
        run(bar.indicator, with: bar, 0.6)
        let bead = bar.indicator.sim.pose.center
        XCTAssertNotEqual(bead, empty)
        XCTAssertTrue(live.insetBy(dx: 10, dy: 10).contains(NSPoint(x: bead.x, y: bead.y)))
        XCTAssertTrue(live.contains(bar.indicator.controls.frame))

        bar.processing()
        XCTAssertNil(bar.heldWords, "a draft isn't worth keeping")
        bar.offer(text, reason: "LocalFlow couldn’t access a text field. Copy your text to paste it yourself.")
        XCTAssertEqual(bar.heldWords, text)
        run(bar.indicator, with: bar, 1.2)
        XCTAssertFalse(bar.indicator.isVisible)
        XCTAssertFalse(bar.indicator.controls.isVisible)
        XCTAssertFalse(bar.ignoresMouseEvents)
        XCTAssertEqual(bar.frame.minY, live.minY - TranscriptCard.liveInset)
        XCTAssertGreaterThan(bar.frame.maxY, live.maxY)

        bar.hide()
        XCTAssertNil(bar.heldWords, "Copy and Discard both end here")
        run(bar.indicator, with: bar, 0.3)
        XCTAssertFalse(bar.isVisible)
    }

    @MainActor
    func testLongTranscriptCanScrollToLastLine() async throws {
        _ = NSApplication.shared
        let text = String(repeating: "This is a long dictation. ", count: 160) + "Last line."
        let card = TranscriptCard(handsFree: false)
        card.offer(text, reason: "Couldn’t verify the cursor. Copy your text to keep it.")
        card.setFrameSize(NSSize(width: TranscriptCard.width, height: card.height))
        let transcript = card.transcript
        let scroll = try XCTUnwrap(transcript.enclosingScrollView)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
        XCTAssertTrue(scroll.hasVerticalScroller)
        transcript.scrollRangeToVisible(NSRange(location: text.utf16.count, length: 0))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertEqual(transcript.string, text)
        XCTAssertTrue(transcript.isSelectable)
        XCTAssertFalse(transcript.isEditable)
    }

    func testReduceMotionDoesNotSlideThePanelAcrossTheScreen() {
        let from = OverlayPose(frame: CGRect(x: 480, y: 40, width: 420, height: 100), opacity: 0)
        let to = OverlayPose(frame: CGRect(x: 480, y: 14, width: 420, height: 190))
        let grow = OverlayMotion(action: .card, from: from, to: to, start: 5, reduced: true)
        XCTAssertEqual(grow.sample(at: 5).frame, to.frame)
        XCTAssertEqual(grow.sample(at: 6), to)
    }

    @MainActor
    func testCaptureSettings() throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALFLOW_CAPTURES"] else {
            throw XCTSkip("Set LOCALFLOW_CAPTURES to render Settings.")
        }

        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for (name, state) in [("setup", SettingsState.State.ready), ("shortcuts", .ready), ("paste", .ready),
                              ("download", .needsDownload), ("installing", .installing),
                              ("failure", .failed), ("ready", .ready), ("dark", .ready)] {
            let host = SettingsWindow()
            let granted = name == "ready" || name == "dark"
            host.flow.shortcutsAllowed = granted || name == "paste"
            host.flow.microphoneAllowed = host.flow.shortcutsAllowed || name == "shortcuts"
            host.flow.pasteAllowed = granted
            host.flow.options.buildsDataset = granted
            host.flow.saved = granted
            host.flow.downloaded = Models.size / 3
            host.flow.state = state
            host.flow.issue = state == .failed ? "Couldn’t load the speech models. If Retry fails, reinstall LocalFlow." : nil
            let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            let settings = NSHostingView(rootView: Preferences(host: host)
                .padding(.top, 14).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = settings
            window.appearance = NSAppearance(named: name == "dark" || name == "paste" ? .darkAqua : .aqua)
            window.setContentSize(settings.fittingSize)
            settings.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            let size = settings.bounds.size
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = size
            settings.cacheDisplay(in: settings.bounds, to: rep)
            let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try image.write(to: folder.appendingPathComponent("settings-\(name).png"))
        }
    }

    /// Shows the real card and bead on the screen for a moment.
    @MainActor
    func testCaptureViews() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALFLOW_CAPTURES"] else {
            throw XCTSkip("Set LOCALFLOW_CAPTURES to render the recording views.")
        }

        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func write(_ context: CGContext, _ name: String) throws {
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
        }

        func canvas(_ size: NSSize, scale: CGFloat) throws -> CGContext {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: scale, y: scale)
            return context
        }

        let words = "I moved the meeting to Thursday"
        let states: [(String, (inout MarkSim) -> Void)] = [
            ("Listening", { _ in }),
            ("Speaking", { $0.level = 0.7; $0.run(0.25) }),
            ("Pointer on the bead", { $0.hover = .bead; $0.run(0.6) }),
            ("Pointer on Finish", { $0.hover = .finish; $0.run(0.6) }),
            ("Transcribing", { $0.release(pressed: false); $0.run(0.9) }),
            ("Done", { $0.release(pressed: false); $0.run(0.6); $0.complete(); $0.run(0.3) }),
            ("No speech detected", { $0.release(pressed: false); $0.run(0.6)
                                    $0.notice(width: 104, within: 10_000); $0.run(0.6) })
        ]
        let row: CGFloat = 46
        let sheet = NSRect(x: 0, y: 0, width: 520, height: row * CGFloat(states.count))
        var frames = [String]()
        for dark in [false, true] {
            // Magnified so the bead's edges can be judged; each pixel is still shaded at the display's 2x.
            let context = try canvas(sheet.size, scale: 4)
            context.setFillColor(gray: dark ? 0.12 : 1, alpha: 1)
            context.fill(sheet)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            for (index, (name, change)) in states.enumerated() {
                let baseline = sheet.height - row * CGFloat(index) - 28
                let line = NSAttributedString(string: words, attributes: [
                    .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: dark ? 0.92 : 0.1, alpha: 1)
                ])
                line.draw(at: NSPoint(x: 150, y: baseline - 4))
                NSAttributedString(string: name, attributes: [
                    .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 0.5, alpha: 1)
                ]).draw(at: NSPoint(x: 14, y: baseline - 1))

                let caret = NSRect(x: 150 + line.size().width, y: baseline - 4, width: 0, height: 18)
                let place = try XCTUnwrap(DictationIndicator.place(after: caret, screens: [sheet]))
                var sim = MarkSim(reduced: false)
                sim.begin(at: V2(place.center.x, place.center.y), stem: V2(place.stem.dx, place.stem.dy), unit: place.unit)
                sim.run(1)
                change(&sim)

                let shader = MarkShader(pose: sim.pose, dark: dark)
                let origin = V2(floor(shader.bounds.min.x), floor(shader.bounds.min.y))
                let width = Int(ceil(shader.bounds.max.x - origin.x) * 2), height = Int(ceil(shader.bounds.max.y - origin.y) * 2)
                let note = name == "No speech detected" ? name : ""
                let started = CACurrentMediaTime()
                for _ in 0..<49 {
                    _ = DictationIndicator.image(shader, note: note, noteSize: 11, origin: origin, width: width, height: height, scale: 2)
                }
                let image = try XCTUnwrap(DictationIndicator.image(shader, note: note, noteSize: 11, origin: origin,
                                                                   width: width, height: height, scale: 2))
                if !dark {
                    frames.append(String(format: "%@: %d x %d px, %.2f ms", name, width, height,
                                         (CACurrentMediaTime() - started) / 50 * 1000))
                }
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: origin.x, y: origin.y, width: Double(width) / 2, height: Double(height) / 2))
            }
            NSGraphicsContext.current = nil
            try write(context, dark ? "bead-dark" : "bead-light")
        }
        try frames.joined(separator: "\n").write(to: folder.appendingPathComponent("bead-frame-times.txt"),
                                                 atomically: true, encoding: .utf8)

        // The real panels, as the app drives them when no field is focused.
        let text = "I moved the meeting to Thursday. Could you send everyone the new time and check that the room is still available?"
        let bar = RecordingBar()
        func snap(_ name: String) throws {
            let card = try XCTUnwrap(bar.contentView)
            let region = bar.frame.insetBy(dx: -30, dy: -30).union(
                bar.frame.insetBy(dx: -30, dy: -30).offsetBy(dx: 0, dy: -TranscriptCard.liveInset))
            let context = try canvas(region.size, scale: 2)
            context.setFillColor(gray: 0.55, alpha: 1)
            context.fill(CGRect(origin: .zero, size: region.size))
            let rep = try XCTUnwrap(card.bitmapImageRepForCachingDisplay(in: card.bounds))
            card.cacheDisplay(in: card.bounds, to: rep)
            context.draw(try XCTUnwrap(rep.cgImage), in: bar.frame.offsetBy(dx: -region.minX, dy: -region.minY))
            context.translateBy(x: bar.indicator.frame.minX - region.minX, y: bar.indicator.frame.minY - region.minY)
            try XCTUnwrap(bar.indicator.contentView?.layer).render(in: context)
            try write(context, name)
        }
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            let suffix = theme == .aqua ? "-light" : "-dark"
            NSApp.appearance = NSAppearance(named: theme)
            bar.listen(handsFree: true, at: nil)
            run(bar.indicator, with: bar, 0.9)
            try snap("card-open" + suffix)
            bar.meter(0.7)
            bar.draft("I moved the meeting to Thursday", typed: false)
            run(bar.indicator, with: bar, 0.4)
            try snap("card-draft" + suffix)
            bar.draft(String(repeating: text + " ", count: 3) + "Thanks.", typed: false)
            run(bar.indicator, with: bar, 0.5)
            try snap("card-scrolled" + suffix)
            bar.processing()
            run(bar.indicator, with: bar, 0.7)
            try snap("card-transcribing" + suffix)
            bar.offer(String(repeating: text + " ", count: 3) + "Thanks.",
                      reason: "LocalFlow couldn’t access a text field. Copy your text to paste it yourself.")
            run(bar.indicator, with: bar, 0.12)
            try snap("card-growing" + suffix)
            run(bar.indicator, with: bar, 1.2)
            try snap("card-offer" + suffix)
            bar.hide()
            run(bar.indicator, with: bar, 0.3)
        }

        bar.offer(String(repeating: text + " ", count: 8), reason: "Check your document before pasting again.")
        run(bar.indicator, with: bar, 0.4)
        try snap("card-cold-long-dark")
        bar.hide()
        NSApp.appearance = nil
    }
}
