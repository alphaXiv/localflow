import AppKit

/// Lends the clipboard to one paste. The text is handed over only when an app asks for it, which shows that one took it.
///
/// A clipboard manager can ask too. The transient mark tells it not to.
@MainActor
final class PasteOffer: NSObject, NSPasteboardItemDataProvider {
    private static var current: PasteOffer?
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
