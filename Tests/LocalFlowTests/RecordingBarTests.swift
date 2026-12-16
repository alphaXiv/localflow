import AppKit
import SwiftUI
import XCTest
@testable import LocalFlow

final class RecordingBarTests: XCTestCase {
    @MainActor
    func testIndicatorChangesOnAcceptWithoutTakingFocus() throws {
        _ = NSApplication.shared
        let indicator = DictationIndicator()
        XCTAssertFalse(indicator.canBecomeKey)
        XCTAssertFalse(indicator.canBecomeMain)
        XCTAssertTrue(indicator.ignoresMouseEvents)

        let mark = indicator.mark
        func render(_ time: TimeInterval, reduced: Bool = false) throws -> Data {
            mark.update(at: time, reduced: reduced)
            let pixels = try XCTUnwrap(mark.bitmapImageRepForCachingDisplay(in: mark.bounds))
            mark.cacheDisplay(in: mark.bounds, to: pixels)
            return try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
        }

        let recording = try render(0.6)
        XCTAssertNotEqual(try render(0), recording)
        mark.acceptedAt = 0.6
        XCTAssertEqual(try render(0.6), recording)
        let changing = try render(0.73)
        let glass = try render(1.1)
        XCTAssertNotEqual(changing, recording)
        XCTAssertNotEqual(changing, glass)
        XCTAssertNotEqual(try render(2.5), glass)

        let still = try render(0.6, reduced: true)
        XCTAssertEqual(try render(2.5, reduced: true), still)
        mark.acceptedAt = nil
        XCTAssertNotEqual(try render(0, reduced: true), still)
        XCTAssertEqual(try render(0.6), recording)
    }

    @MainActor
    func testHourglassLeavesClearSpaceAroundTheWaist() throws {
        _ = NSApplication.shared
        let indicator = DictationIndicator()
        let mark = indicator.mark
        mark.acceptedAt = 0
        mark.update(at: 1, reduced: true)

        let pixels = try XCTUnwrap(mark.bitmapImageRepForCachingDisplay(in: mark.bounds))
        mark.cacheDisplay(in: mark.bounds, to: pixels)
        let mid = pixels.pixelsHigh / 2
        let x = pixels.pixelsWide / 3
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: x, y: mid)).alphaComponent, 0)
        XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: x, y: mid / 3)).alphaComponent, 0.8)
    }

    @MainActor
    func testIndicatorStaysWithTheCaretOnItsOwnDisplay() throws {
        let screens = [NSRect(x: -900, y: 0, width: 900, height: 600), NSRect(x: 0, y: 0, width: 800, height: 600)]
        var caret = NSRect(x: -420, y: 270, width: 0, height: 17)
        let rect = try XCTUnwrap(DictationIndicator.frame(after: caret, screens: screens))
        XCTAssertGreaterThan(rect.minX, caret.maxX)
        XCTAssertGreaterThan(rect.midY, caret.midY)
        caret.size.height = 26
        let tall = try XCTUnwrap(DictationIndicator.frame(after: caret, screens: screens))
        XCTAssertGreaterThan(tall.width, rect.width)
        caret.origin.y = 574
        XCTAssertNil(DictationIndicator.frame(after: caret, screens: screens))
        caret.origin = NSPoint(x: -1, y: 270)
        XCTAssertNil(DictationIndicator.frame(after: caret, screens: screens))
    }

    @MainActor
    func testIndicatorClearsTheFollowingTextWhenDictatingInTheMiddle() throws {
        let screen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let caret = NSRect(x: 230, y: 360, width: 0, height: 20)
        let rect = try XCTUnwrap(DictationIndicator.frame(after: caret, atEnd: false, screens: [screen]))
        XCTAssertEqual(rect.midX, caret.maxX)
        XCTAssertGreaterThan(rect.minY, caret.maxY)
    }

    @MainActor
    func testBottomPreviewSharesTheBarRowUnlessTheDisplayIsTooNarrow() throws {
        _ = NSApplication.shared
        let caption = DraftCaption()
        for width in [720, 1440] {
            let area = NSRect(x: -width, y: 120, width: width, height: 600)
            let bar = RecordingEdge.bottom.frame(for: NSSize(width: 102, height: 30), in: area)
            let origin = try XCTUnwrap(caption.origin(beside: bar, edge: .bottom, in: area))
            let frame = NSRect(origin: origin, size: caption.frame.size)
            XCTAssertTrue(area.contains(frame))
            XCTAssertFalse(frame.intersects(bar))
            if width == 1440 { XCTAssertEqual(frame.midY, bar.midY) }
            else { XCTAssertGreaterThan(frame.minY, bar.maxY) }
        }
    }

    @MainActor
    func testLongTranscriptCanScrollToLastLine() async throws {
        _ = NSApplication.shared
        let text = String(repeating: "This is a long dictation. ", count: 160) + "Last line."
        let card = TranscriptCard(text: text, reason: "Couldn’t verify the cursor. Copy your text to keep it.")
        card.layoutSubtreeIfNeeded()
        let transcript = card.transcript
        let scroll = try XCTUnwrap(transcript.enclosingScrollView)
        transcript.scrollRangeToVisible(NSRange(location: text.utf16.count, length: 0))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertEqual(transcript.string, text)
        XCTAssertTrue(transcript.isSelectable)
        XCTAssertFalse(transcript.isEditable)
    }

    @MainActor
    func testDragSnapsToNearestTargetInsideVisibleScreen() async throws {
        _ = NSApplication.shared
        let area = NSRect(x: 60, y: 42, width: 901, height: 601)
        let guides = EdgeGuides(screenSize: NSSize(width: 961, height: 670), area: area, length: 102)
        guides.highlight(at: NSPoint(x: 100, y: 420))
        XCTAssertEqual(guides.nearest?.frame, NSRect(x: 74, y: 292, width: 30, height: 102))
        guides.highlight(at: NSPoint(x: 910, y: 380))
        XCTAssertEqual(guides.nearest?.frame, NSRect(x: 917, y: 292, width: 30, height: 102))
        guides.highlight(at: NSPoint(x: 450, y: 100))
        XCTAssertEqual(guides.nearest?.frame, NSRect(x: 460, y: 56, width: 102, height: 30))
    }

    @MainActor
    func testHandsFreeButtonsWorkWithoutTakingFocus() async throws {
        _ = NSApplication.shared
        let bar = RecordingBar()
        XCTAssertFalse(bar.canBecomeKey)
        let capsule = RecordingCapsule(mode: .handsFree, edge: .right)
        bar.contentView = capsule
        var actions = [String]()
        bar.onCancel = { actions.append("cancel") }
        bar.onFinish = { actions.append("finish") }
        for button in capsule.subviews.compactMap({ $0 as? NSButton }) {
            button.performClick(nil)
        }
        XCTAssertEqual(actions.sorted(), ["cancel", "finish"])
    }

    func testFastDropChangesAxisOnlyWhenTheBarIsRound() {
        let bottom = OverlayPose(frame: CGRect(x: 125, y: 60, width: 102, height: 30), controls: 1)
        let left = OverlayPose(frame: CGRect(x: 14, y: 200, width: 30, height: 102), controls: 1)
        let snap = OverlayMotion(action: .dock, from: bottom, to: left, start: 9, reduced: false)

        XCTAssertEqual(snap.sample(at: 9), bottom)
        for i in 1...60 {
            let pose = snap.sample(at: 9 + Double(i) / 180)
            XCTAssertEqual(min(pose.frame.width, pose.frame.height), 30)
            if pose.frame.width == 30 && pose.frame.height == 30 {
                XCTAssertEqual(pose.controls, 0)
            }
        }
        XCTAssertEqual(snap.sample(at: 10), left)
    }

    func testReleaseDuringDockStartsProcessingWhereTheBarIs() {
        let dot = OverlayPose(frame: CGRect(x: 420, y: 330, width: 30, height: 30))
        let side = OverlayPose(frame: CGRect(x: 14, y: 110, width: 30, height: 72))
        let snap = OverlayMotion(action: .dock, from: dot, to: side, start: 0, reduced: false)
        let release = snap.sample(at: 0.21)
        let spinner = OverlayPose(frame: CGRect(x: 14, y: 104, width: 30, height: 84), processing: 1)
        let processing = OverlayMotion(action: .process, from: release, to: spinner, start: 0.21, reduced: false)

        XCTAssertEqual(processing.sample(at: 0.21), release)
        XCTAssertEqual(processing.sample(at: 0.5), spinner)
    }

    func testReduceMotionDoesNotSlideThePanelAcrossTheScreen() {
        let from = OverlayPose(frame: CGRect(x: 480, y: 40, width: 30, height: 30))
        let to = OverlayPose(frame: CGRect(x: 14, y: 110, width: 30, height: 72))
        let snap = OverlayMotion(action: .dock, from: from, to: to, start: 5, reduced: true)
        XCTAssertEqual(snap.sample(at: 5), to)
    }

    @MainActor
    func testCaptureViews() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALFLOW_CAPTURES"] else {
            throw XCTSkip("Set LOCALFLOW_CAPTURES to render the recording views.")
        }

        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func capture(_ view: NSView, _ name: String) throws {
            view.layoutSubtreeIfNeeded()
            let size = view.bounds.size
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = size
            view.cacheDisplay(in: view.bounds, to: rep)
            let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try image.write(to: folder.appendingPathComponent(name + ".png"))
        }

        for (name, state) in [("setup", SettingsState.State.ready), ("shortcuts", .ready), ("paste", .ready),
                              ("download", .needsDownload),
                              ("failure", .failed), ("ready", .ready), ("dark", .ready)] {
            let host = SettingsWindow()
            let granted = name == "ready" || name == "dark"
            host.flow.shortcutsAllowed = granted || name == "paste"
            host.flow.microphoneAllowed = host.flow.shortcutsAllowed || name == "shortcuts"
            host.flow.pasteAllowed = granted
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
            try capture(settings, "settings-" + name)
        }

        for mode in [RecordingCapsule.Mode.handsFree, .hold, .processing] {
            let capsule = RecordingCapsule(mode: mode, edge: .bottom)
            [0.1, 0.23, 0.64, 0.39, 0.82, 0.52, 0.24, 0.45, 0.21, 0.09].forEach { capsule.meter($0) }
            capsule.advance(by: 0.5)
            try capture(capsule, "bar-\(mode)")
            if mode != .processing {
                capsule.orient(edge: .right)
                try capture(capsule, "bar-\(mode)-vertical")
            }
        }

        let area = NSRect(x: 0, y: 0, width: 640, height: 360)
        let guides = EdgeGuides(screenSize: area.size, area: area, length: 102)
        guides.highlight(at: NSPoint(x: 610, y: 170))
        try capture(guides, "bar-guides")

        let text = "I moved the meeting to Thursday. Could you send everyone the new time and check that the room is still available?"
        let caption = DraftCaption()
        XCTAssertFalse(caption.canBecomeKey)
        XCTAssertTrue(caption.ignoresMouseEvents)
        let captionView = try XCTUnwrap(caption.contentView)
        caption.update("I moved the meeting to Thursday")
        let example = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 70))
        let waveform = RecordingCapsule(mode: .handsFree, edge: .bottom)
        [0.10, 0.23, 0.64, 0.39, 0.82, 0.52, 0.24, 0.45, 0.21, 0.09].forEach { waveform.meter($0) }
        waveform.advance(by: 0.5)
        waveform.setFrameOrigin(NSPoint(x: 20, y: 20))
        let origin = try XCTUnwrap(caption.origin(beside: waveform.frame, edge: .bottom, in: example.bounds))
        captionView.setFrameOrigin(origin)
        example.addSubview(waveform)
        example.addSubview(captionView)
        let indicator = DictationIndicator()
        let glyph = indicator.mark
        example.addSubview(glyph)
        func positionIndicator() {
            let center = caption.indicatorCenter
            glyph.setFrameOrigin(NSPoint(x: captionView.frame.minX + center.x - caption.frame.minX - glyph.bounds.midX,
                                         y: captionView.frame.minY + center.y - caption.frame.minY - glyph.bounds.midY))
        }
        glyph.update(at: 0, reduced: false)
        positionIndicator()
        try capture(example, "draft")
        caption.update(text)
        positionIndicator()
        waveform.beginProcessing()
        waveform.present(controls: 0, processing: 1)
        glyph.acceptedAt = 0
        glyph.update(at: 1, reduced: false)
        try capture(example, "draft-long")

        let longCard = TranscriptCard(
            text: String(repeating: text + " ", count: 8),
            reason: "Check your document before pasting again."
        )
        try capture(longCard, "card-long")

        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            let card = TranscriptCard(text: text, reason: "No text field selected. Copy your text to keep it.")
            card.appearance = NSAppearance(named: theme)
            try capture(card, theme == .aqua ? "card-light" : "card-dark")
        }
    }
}
