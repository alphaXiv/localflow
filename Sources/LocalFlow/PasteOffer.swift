import AppKit

/// Lends the clipboard to one paste. The text is handed over only when an app asks for it, which shows that one took it.
///
/// A clipboard manager can ask too. The transient mark tells it not to.
@MainActor
final class PasteOffer: NSObject, NSPasteboardItemDataProvider {
    /// What became of a paste. `unsent` when macOS or whoever asked for it no longer allowed it.
    enum Outcome { case taken, ignored, unsent, otherApp, secure }

    private(set) static var current: PasteOffer?
    /// The latest paste. Each one waits for the one before it.
    private(set) static var latest: Task<Void, Never>?
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let text: String
    private let board: NSPasteboard
    private let previous: [NSPasteboardItem]
    private var change = 0
    private(set) var isTaken = false

    init(_ text: String, on board: NSPasteboard) {
        // An offer still standing holds the clipboard that has to come back.
        Self.current?.withdraw()
        self.text = text
        self.board = board
        previous = (board.pasteboardItems ?? []).map { source in
            let copy = NSPasteboardItem()
            for type in source.types {
                if let data = source.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        super.init()

        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.string])
        item.setData(Data(), forType: Self.transient)
        board.prepareForNewContents(with: .currentHostOnly)
        board.writeObjects([item])
        change = board.changeCount
        Self.current = self
    }

    nonisolated func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        item.setString(text, forType: type)
        MainActor.assumeIsolated { isTaken = true }
    }

    /// Pastes words into `app`, as long as it is in front. `then` hears once what became of them:
    /// right away if an app took them, and otherwise when they can't land any more.
    static func paste(_ words: String, into app: NSRunningApplication?, in mac: EditBox.Surroundings,
                      while isWanted: @escaping () -> Bool, then: @escaping (Outcome) -> Void) {
        func obstacle() -> Outcome? {
            guard let app, mac.frontApp()?.processIdentifier == app.processIdentifier else { return .otherApp }
            return mac.isSecure() ? .secure : nil
        }

        latest = Task { [latest] in
            await latest?.value
            // The app gets the keyboard back a moment after a box lets go of it.
            try? await Task.sleep(for: .milliseconds(60))
            guard isWanted(), mac.canPaste() else { return then(.unsent) }
            if let obstacle = obstacle() { return then(obstacle) }

            // What comes next, typed or dictated, would otherwise touch the last word.
            let offer = PasteOffer(words.last?.isWhitespace == true ? words : words + " ", on: mac.clipboard)
            // Putting aside what was on the clipboard can take long enough to switch apps.
            if let obstacle = obstacle() {
                offer.withdraw()
                return then(obstacle)
            }
            guard let app, mac.pressPaste(app.processIdentifier) else {
                offer.withdraw()
                return then(.unsent)
            }

            let isTaken = await offer.isTaken(within: .seconds(3))
            if isTaken {
                then(.taken)
                // An app can ask more than once, and a clipboard manager may have asked before it.
                try? await Task.sleep(for: .seconds(2))
            }
            offer.withdraw()
            if !isTaken { then(offer.isTaken ? .taken : .ignored) }
        }
    }

    func isTaken(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !isTaken, .now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return isTaken
    }

    /// Puts the clipboard back, unless something else was copied since.
    func withdraw() {
        guard Self.current === self else { return }
        Self.current = nil
        guard board.changeCount == change else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !previous.isEmpty { board.writeObjects(previous) }
    }
}
