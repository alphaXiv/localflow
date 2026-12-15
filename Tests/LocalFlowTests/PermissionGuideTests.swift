import AppKit
import SwiftUI
import XCTest
@testable import LocalFlow

final class PermissionGuideTests: XCTestCase {
    @MainActor
    func testSettingsRechecksPasteAndSurvivesAChangeOfOwner() async throws {
        _ = NSApplication.shared
        let name = UUID().uuidString
        let host = SettingsWindow()
        guard host.listen(name) else { return XCTFail("Could not open the settings port") }
        defer { host.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let first = LocalFlow()
        first.attachSettings(name)
        try await Task.sleep(for: .milliseconds(400))
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "LocalFlow" })
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { window.close() }
        let number = window.windowNumber

        let trusted = AXIsProcessTrusted()
        first.settings.pasteAllowed = !trusted
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(first.settings.pasteAllowed, trusted)
        XCTAssertEqual(host.flow.pasteAllowed, trusted)

        first.detachSettings()
        XCTAssertTrue(window.isVisible)
        let second = LocalFlow()
        second.settings.state = .ready
        second.attachSettings(name)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(host.flow.state, .ready)
        XCTAssertEqual(window.windowNumber, number)
        XCTAssertTrue(window.isVisible)
        second.detachSettings()
        try await Task.sleep(for: .milliseconds(330))
    }

    @MainActor
    func testDragWritesRunningBundleAsFileURL() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        guard !board.name.rawValue.isEmpty else { throw XCTSkip("Private pasteboard unavailable.") }
        defer { board.releaseGlobally() }
        board.clearContents()

        let item = AppDragView().draggingItem(at: .zero)
        let writer = try XCTUnwrap(item.item as? NSPasteboardWriting)
        XCTAssertTrue(board.writeObjects([writer]))
        let url = try XCTUnwrap(board.string(forType: .fileURL))
        XCTAssertEqual(URL(string: url), Bundle.main.bundleURL)
    }

    @MainActor
    func testEntireAppRowAcceptsDragWithoutActivatingPanel() async throws {
        _ = NSApplication.shared
        let panel = PermissionGuide()
        panel.setCard(.shortcuts, icon: NSApp.applicationIconImage)
        let card = try XCTUnwrap(panel.contentView)
        card.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        XCTAssertFalse(panel.canBecomeKey)
        for x in [32, card.bounds.midX, card.bounds.maxX - 32] {
            let hit = card.hitTest(CGPoint(x: x, y: 35))
            XCTAssertTrue(hit is AppDragView, "Hit \(String(describing: hit))")
        }
    }

    @MainActor
    func testGuideHidesBeforeDropAndReturnsOnlyForCancelledDrag() async throws {
        _ = NSApplication.shared
        let panel = PermissionGuide()
        panel.setCard(.shortcuts, icon: NSApp.applicationIconImage)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        defer { panel.dismiss() }

        let card = try XCTUnwrap(panel.contentView)
        card.layoutSubtreeIfNeeded()
        let row = try XCTUnwrap(card.hitTest(CGPoint(x: card.bounds.midX, y: 35)) as? AppDragView)
        XCTAssertTrue(panel.isVisible)

        let cancelled = NSDraggingSession()
        row.draggingSession(cancelled, willBeginAt: .zero)
        XCTAssertFalse(panel.isVisible)
        row.draggingSession(cancelled, endedAt: .zero, operation: [])
        XCTAssertTrue(panel.isVisible)

        let accepted = NSDraggingSession()
        row.draggingSession(accepted, willBeginAt: .zero)
        XCTAssertFalse(panel.isVisible)
        row.draggingSession(accepted, endedAt: .zero, operation: .copy)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testGuideDocksBelowSettingsAndFollowsItAcrossScreens() async throws {
        let size = CGSize(width: 428, height: 118)
        let left = CGRect(x: -1440, y: 40, width: 1440, height: 840)
        let settings = CGRect(x: -1200, y: 200, width: 700, height: 640)
        let origin = try XCTUnwrap(PermissionGuide.origin(for: size, settings: settings, visible: left, permission: .accessibility))
        XCTAssertLessThan(origin.y + size.height, settings.minY)
        XCTAssertGreaterThan(origin.x + size.width / 2, settings.midX)
        XCTAssertTrue(left.contains(CGRect(origin: origin, size: size)))

        let right = CGRect(x: 0, y: 25, width: 1280, height: 710)
        for x in [-210, 370, 735] {
            let moved = CGRect(x: x, y: 32, width: 700, height: 680)
            let point = try XCTUnwrap(PermissionGuide.origin(for: size, settings: moved, visible: right, permission: .shortcuts))
            let card = CGRect(origin: point, size: size)
            XCTAssertTrue(right.contains(card))
            XCTAssertLessThan(card.maxY, moved.maxY - 375)
        }

        let clipped = CGRect(x: 100, y: -220, width: 700, height: 680)
        XCTAssertNil(PermissionGuide.origin(for: size, settings: clipped, visible: right, permission: .shortcuts))
    }

    @MainActor
    func testCapturePermissionGuide() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALFLOW_CAPTURES"] else {
            throw XCTSkip("Set LOCALFLOW_CAPTURES to render the permission guide.")
        }

        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let renderer = ImageRenderer(content: FlowMark().frame(width: 32, height: 32))
        renderer.scale = 2
        let icon = try XCTUnwrap(renderer.nsImage)

        for (name, permission, theme) in [("shortcuts", PermissionGuide.Permission.shortcuts, NSAppearance.Name.aqua),
                                          ("accessibility", .accessibility, .darkAqua)] {
            let panel = PermissionGuide()
            panel.appearance = NSAppearance(named: theme)
            panel.setCard(permission, icon: icon)
            let card = try XCTUnwrap(panel.contentView)
            card.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()

            let size = card.bounds.size
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.size = size
            card.cacheDisplay(in: card.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("guide-\(name).png"))
        }
    }
}
