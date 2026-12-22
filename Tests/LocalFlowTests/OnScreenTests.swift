import AppKit
import Carbon.HIToolbox
import XCTest
@testable import LocalFlow

/// Opens the box over a real app and types with real keys. It takes over the screen, the keyboard and the clipboard
/// for about three minutes, so it runs only when asked, from a terminal that is allowed in Accessibility settings:
///
///     LOCALFLOW_ON_SCREEN=1 swift test --filter OnScreenTests
final class OnScreenTests: XCTestCase {
    private static let rounds = 50

    /// A window with a text view, which writes down what it holds.
    private static let target = """
        import AppKit

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let text = NSTextView(frame: window.contentLayoutRect)
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        window.contentView = text
        window.center()

        let menu = NSMenu(), edit = NSMenuItem()
        menu.addItem(edit)
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        app.mainMenu = menu

        DistributedNotificationCenter.default().addObserver(forName: .init("org.alphaxiv.localflow.target"), object: nil, queue: .main) {
            window.makeFirstResponder($0.object as? String == "focus" ? text : nil)
        }
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            try? text.string.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(text)
        app.activate()
        app.run()
        """

    /// How often each step passed, in the order they first ran.
    private var steps: [(name: String, passed: Int, failures: [Int])] = []

    private func check(_ step: String, _ passed: Bool, round: Int) {
        let index = steps.firstIndex { $0.name == step } ?? steps.count
        if index == steps.count { steps.append((step, 0, [])) }
        if passed { steps[index].passed += 1 } else { steps[index].failures.append(round) }
    }

    /// Waits as an app does, handling its events.
    @MainActor
    private func wait(_ limit: Double = 2, until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: limit)
        while !condition() {
            guard Date() < deadline else { return false }
            let next = Date(timeIntervalSinceNow: 0.005)
            if let event = NSApp.nextEvent(matching: .any, until: next, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
        return true
    }

    /// Sends a key to whoever has the keyboard, as long as the test's own app is in front.
    @MainActor
    private func post(_ key: Int, down: Bool, _ character: String = "", _ flags: CGEventFlags = [], repeats: Bool = false,
                      over app: NSRunningApplication) throws {
        guard NSWorkspace.shared.frontmostApplication == app else {
            throw Stopped(errorDescription: "Another app came to the front, so the check stopped before typing into it.")
        }
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down))
        if !character.isEmpty { event.keyboardSetUnicodeString(stringLength: 1, unicodeString: Array(character.utf16)) }
        event.flags = flags
        if repeats { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.post(tap: .cghidEventTap)
    }

    @MainActor
    private func press(_ key: Int, _ character: String = "", _ flags: CGEventFlags = [], over app: NSRunningApplication) throws {
        try post(key, down: true, character, flags, over: app)
        try post(key, down: false, character, flags, over: app)
    }

    /// Holds Return for 600 ms, repeating as a keyboard set to its fastest does.
    @MainActor
    private func holdReturn(over app: NSRunningApplication) throws {
        try post(kVK_Return, down: true, over: app)
        _ = wait(0.225) { false }
        for _ in 0..<12 {
            try post(kVK_Return, down: true, repeats: true, over: app)
            _ = wait(0.03) { false }
        }
        try post(kVK_Return, down: false, over: app)
    }

    private struct Stopped: LocalizedError { let errorDescription: String? }

    @MainActor
    func testFiftyDictationsLandInARealAppAndOneNobodyTakesComesBack() throws {
        guard ProcessInfo.processInfo.environment["LOCALFLOW_ON_SCREEN"] != nil else {
            throw XCTSkip("Set LOCALFLOW_ON_SCREEN to take over the screen, keyboard and clipboard for about three minutes.")
        }
        guard CGPreflightPostEventAccess() else {
            throw Stopped(errorDescription: "Allow this terminal in System Settings > Privacy & Security > Accessibility, then try again.")
        }

        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let bundle = folder.appending(path: "Target.app"), contents = folder.appending(path: "contents.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        try build(bundle, in: folder)

        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [contents.path]
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        func running() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "org.alphaxiv.localflow.target").first }
        guard wait(20, until: { running() != nil && NSWorkspace.shared.frontmostApplication == running() }), let app = running() else {
            running()?.forceTerminate()
            throw Stopped(errorDescription: "The test app didn’t come to the front.")
        }
        defer { app.forceTerminate() }

        let clipboard = NSPasteboard.general
        let original = (clipboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            clipboard.clearContents()
            clipboard.writeObjects(original.map { contents in
                let item = NSPasteboardItem()
                for (type, data) in contents { item.setData(data, forType: type) }
                return item
            })
        }
        let marker = "copied before " + UUID().uuidString
        clipboard.clearContents()
        clipboard.setString(marker, forType: .string)
        func text() -> String { (try? String(contentsOf: contents, encoding: .utf8)) ?? "" }

        func dictate(_ words: String) -> EditBox {
            let box = EditBox(folder: { nil })
            box.listen()
            box.write(words)
            return box
        }
        func finish(_ words: String, in box: EditBox) {
            box.takeKeyboard()
            box.settle(words, phrases: [], audio: .init(name: "None", samples: [0]), began: .now)
        }

        defer { report() }
        var delays: [Double] = []
        for round in 1...Self.rounds {
            let before = text(), words = "Round \(round) is her"
            let box = dictate(words)
            defer { box.close() }
            try press(kVK_ANSI_Minus, "-", over: app)
            check("The app keeps the keyboard while words arrive", wait { text() == before + "-" }, round: round)

            finish(words, in: box)
            check("The box takes the keyboard", wait { box.isKeyWindow }, round: round)
            check("The app stays in front of LocalFlow", NSWorkspace.shared.frontmostApplication == app && !NSApp.isActive, round: round)
            try press(kVK_ANSI_E, "e", over: app)
            check("Typing edits the box", wait { box.text.string == words + "e" }, round: round)

            let held = round.isMultiple(of: 5)
            if held { try holdReturn(over: app) } else { try press(kVK_Return, over: app) }
            let start = Date()
            let landed = wait { text() == before + "-" + words + "e " }
            if landed { delays.append(Date().timeIntervalSince(start)) }
            check(held ? "Return held for 600 ms pastes once and adds no line" : "Return pastes the edited words", landed, round: round)
            check("The box sees that they landed", wait { box.isPasted } && !box.isOpen, round: round)
            try press(kVK_ANSI_Period, ".", over: app)
            check("The app has the keyboard back", wait { text() == before + "-" + words + "e ." }, round: round)
            check("The clipboard comes back", wait(4) { clipboard.string(forType: .string) == marker }, round: round)
        }
        if let slowest = delays.max() {
            print(String(format: "Return to pasted: usually %.0f ms, at most %.0f ms", delays.sorted()[delays.count / 2] * 1_000, slowest * 1_000))
        }

        let last = Self.rounds + 1, before = text(), words = "Nobody takes this"
        let box = dictate(words)
        defer { box.close() }
        let focus = DistributedNotificationCenter.default()
        focus.postNotificationName(.init("org.alphaxiv.localflow.target"), object: "none", deliverImmediately: true)
        _ = wait(0.5) { false }
        finish(words, in: box)
        _ = wait { box.isKeyWindow }
        try press(kVK_Return, over: app)
        check("The box closes on Return", wait { !box.isOpen }, round: last)
        check("Words nobody took come back", wait(5) { box.isOpen } && box.text.string == words && !box.isPasted, round: last)
        check("The clipboard is back by then", clipboard.string(forType: .string) == marker, round: last)
        check("The app stays in front then too", NSWorkspace.shared.frontmostApplication == app && !box.isKeyWindow, round: last)

        let newer = dictate("A newer one")
        defer { newer.close() }
        check("Both boxes are in sight", box.isVisible && newer.isVisible && !box.frame.intersects(newer.frame), round: last)
        finish("A newer one", in: newer)
        check("The newer box has the keyboard", wait { newer.isKeyWindow } && EditBox.inUse == newer, round: last)
        try press(kVK_Escape, over: app)
        check("Esc closes only the newer box", wait { !newer.isOpen } && box.isOpen, round: last)

        focus.postNotificationName(.init("org.alphaxiv.localflow.target"), object: "focus", deliverImmediately: true)
        _ = wait(0.5) { false }
        box.takeKeyboard()
        _ = wait { box.isKeyWindow }
        try press(kVK_Return, over: app)
        check("Return then pastes them", wait { text() == before + words } && !box.isOpen, round: last)
        check("The clipboard comes back after that", wait(4) { clipboard.string(forType: .string) == marker }, round: last)
    }

    private func build(_ bundle: URL, in folder: URL) throws {
        let binaries = bundle.appending(path: "Contents/MacOS"), source = folder.appending(path: "main.swift")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try Self.target.write(to: source, atomically: true, encoding: .utf8)
        let info = ["CFBundleIdentifier": "org.alphaxiv.localflow.target", "CFBundleExecutable": "Target", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: bundle.appending(path: "Contents/Info.plist"))

        let compiler = try Process.run(URL(filePath: "/usr/bin/xcrun"),
                                       arguments: ["swiftc", source.path, "-o", binaries.appending(path: "Target").path])
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { throw Stopped(errorDescription: "The test app didn’t compile.") }
    }

    private func report() {
        for step in steps {
            let rounds = step.passed + step.failures.count
            print("\(step.failures.isEmpty ? "PASS" : "FAIL") \(step.passed)/\(rounds)  \(step.name)")
            XCTAssert(step.failures.isEmpty, "\(step.name) failed in rounds \(step.failures)")
        }
    }
}
