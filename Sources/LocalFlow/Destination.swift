import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
struct Destination: DraftField {
    private let field: AXUIElement
    private let pid: pid_t
    private let selection: CFRange?
    private let characterCount: Int?
    let secure: Bool

    private static func read(_ name: String, in element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func selectedRange(_ value: CFTypeRef?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    static func focused() -> Destination? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let owner = NSWorkspace.shared.frontmostApplication,
              owner.processIdentifier != getpid() else { return nil }
        let pid = owner.processIdentifier
        let destination = resolve(pid: pid, read: read)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return destination
    }

    static func resolve(pid: pid_t, read: (String, AXUIElement) -> CFTypeRef?) -> Destination? {
        func element(_ name: String, in parent: AXUIElement) -> AXUIElement? {
            guard let ref = read(name, parent), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return (ref as! AXUIElement)
        }

        @MainActor func destination(_ field: AXUIElement) -> Destination? {
            AXUIElementSetMessagingTimeout(field, 0.2)
            let secure = read(kAXSubroleAttribute, field) as? String == kAXSecureTextFieldSubrole
                || read("AXProtectedContent", field) as? Bool == true
            let role = read(kAXRoleAttribute, field) as? String
            let selection = selectedRange(read(kAXSelectedTextRangeAttribute, field))
            let textRole = role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole
            let selectable = selection != nil && role != "AXWebArea" && role != kAXStaticTextRole
            guard secure || textRole || selectable else { return nil }

            let count = secure ? nil : read(kAXNumberOfCharactersAttribute, field) as? Int
            return Destination(field: field, pid: pid, selection: selection, characterCount: count, secure: secure)
        }

        @MainActor func editor(for focus: AXUIElement) -> Destination? {
            if let direct = destination(focus) { return direct }
            guard let parent = element("AXEditableAncestor", in: focus), !CFEqual(parent, focus) else { return nil }
            return destination(parent)
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)

        // Electron can withhold its focused editor until a client requests accessibility.
        let manual = "AXManualAccessibility"
        if read(manual, app) as? Bool == false {
            AXUIElementSetAttributeValue(app, manual as CFString, kCFBooleanTrue)
        }

        if let field = element(kAXFocusedUIElementAttribute, in: app), let direct = editor(for: field) {
            return direct
        }

        // A web editor can belong to a separate content process. Its window must still be the active one.
        let system = AXUIElementCreateSystemWide()
        guard let active = element(kAXFocusedWindowAttribute, in: app),
              let field = element(kAXFocusedUIElementAttribute, in: system),
              let window = element(kAXWindowAttribute, in: field),
              CFEqual(window, active), read(kAXFocusedAttribute, field) as? Bool != false else { return nil }
        return editor(for: field)
    }

    enum Delivery { case inserted, changed, unconfirmed }

    private var stillFocused: Bool {
        guard !secure, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focused(), !current.secure, current.pid == pid,
              CFEqual(current.field, field), current.characterCount == characterCount else { return false }
        if let selection {
            return current.selection?.location == selection.location && current.selection?.length == selection.length
        }
        return current.selection == nil && characterCount == 0
    }

    func makeDraft() -> LiveDraft? {
        guard !secure, let selection, selection.length == 0, selection.location >= 0,
              let characterCount, selection.location <= characterCount else { return nil }
        for name in [kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute] {
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(field, name as CFString, &writable) == .success,
                  writable.boolValue else { return nil }
        }
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(field, &names) == .success,
              (names as? [String])?.contains(kAXStringForRangeParameterizedAttribute) == true else { return nil }
        return LiveDraft(field: self, start: selection.location, originalCount: characterCount)
    }

    func snapshot(in range: NSRange) -> (count: Int, selection: NSRange, text: String)? {
        guard let current = Self.focused(), !current.secure, current.pid == pid, CFEqual(current.field, field),
              let count = current.characterCount, let selection = current.selection else { return nil }
        let selected = NSRange(location: selection.location, length: selection.length)
        if range.length == 0 { return (count, selected, "") }

        var owned = CFRange(location: range.location, length: range.length)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &owned),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                         parameter, &value) == .success,
              let actual = value as? String else { return nil }
        return (count, selected, actual)
    }

    func select(_ range: NSRange) -> Bool {
        var selection = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &selection) else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    func replaceSelection(with text: String) -> Bool {
        AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    private func pasteCommand() -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let bar = Self.read(kAXMenuBarAttribute, in: app),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }

        func children(_ element: AXUIElement) -> [AXUIElement] {
            Self.read(kAXChildrenAttribute, in: element) as? [AXUIElement] ?? []
        }

        for heading in children(bar as! AXUIElement) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { break }
            guard let menu = children(heading).first else { continue }
            for item in children(menu) {
                guard let key = Self.read(kAXMenuItemCmdCharAttribute, in: item) as? String,
                      key.uppercased() == "V",
                      Self.read(kAXMenuItemCmdModifiersAttribute, in: item) as? Int == 0,
                      Self.read(kAXEnabledAttribute, in: item) as? Bool == true else { continue }
                return item
            }
        }
        return nil
    }

    private func confirmInsertion(of text: String) async -> Bool {
        let length = text.utf16.count
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(35))
            if let selection, let range = Self.selectedRange(Self.read(kAXSelectedTextRangeAttribute, in: field)),
               range.location == selection.location + length, range.length == 0 { return true }
            if let characterCount, let count = Self.read(kAXNumberOfCharactersAttribute, in: field) as? Int,
               count != characterCount, count == characterCount + length - (selection?.length ?? 0) { return true }
        }
        return false
    }

    func insert(_ text: String) async -> Delivery {
        guard stillFocused else { return .changed }
        let paste = pasteCommand()
        guard stillFocused else { return .changed }

        var sent = false
        let inserted = await withTemporaryPaste(text, on: .general) {
            guard self.stillFocused else { return false }
            if let paste {
                let result = AXUIElementPerformAction(paste, kAXPressAction as CFString)
                // A timeout can mean the editor already accepted the paste. Never issue it twice.
                sent = result == .success || result == .cannotComplete
            }
            if !sent {
                guard CGPreflightPostEventAccess(), self.stillFocused,
                      let source = CGEventSource(stateID: .privateState) else { return false }
                let keys: [(CGKeyCode, Bool)] = [(55, true), (9, true), (9, false), (55, false)]
                let events = keys.compactMap { CGEvent(keyboardEventSource: source, virtualKey: $0, keyDown: $1) }
                guard events.count == keys.count else { return false }
                for (index, event) in events.enumerated() {
                    event.flags = index == events.count - 1 ? [] : .maskCommand
                    event.postToPid(self.pid)
                }
                sent = true
            }
            return await self.confirmInsertion(of: text)
        }
        if sent { return inserted ? .inserted : .unconfirmed }

        guard stillFocused else { return .changed }
        guard selection != nil, replaceSelection(with: text) else { return .unconfirmed }
        return await confirmInsertion(of: text) ? .inserted : .unconfirmed
    }
}

@MainActor
protocol DraftField {
    func snapshot(in range: NSRange) -> (count: Int, selection: NSRange, text: String)?
    func select(_ range: NSRange) -> Bool
    func replaceSelection(with text: String) -> Bool
}

@MainActor
final class LiveDraft {
    private let field: any DraftField
    private let start: Int
    private let originalCount: Int
    private(set) var text = ""
    private(set) var interrupted = false

    init(field: any DraftField, start: Int, originalCount: Int) {
        self.field = field
        self.start = start
        self.originalCount = originalCount
    }

    private func matches(_ words: String, selecting suffix: Int = 0) -> Bool {
        let owned = NSRange(location: start, length: words.utf16.count)
        guard let current = field.snapshot(in: owned) else { return false }
        return current.count == originalCount + owned.length
            && current.selection == NSRange(location: NSMaxRange(owned) - suffix, length: suffix)
            && current.text.utf16.elementsEqual(words.utf16)
    }

    @discardableResult
    func update(_ words: String) -> Bool {
        guard !interrupted else { return false }
        interrupted = true
        guard matches(text) else { return false }

        // Accessibility counts UTF-16 units. Never select just part of a grapheme.
        var prefix = 0
        var index = words.startIndex
        for character in text {
            guard index < words.endIndex, character.utf16.elementsEqual(words[index].utf16) else { break }
            prefix += character.utf16.count
            words.formIndex(after: &index)
        }

        let changed = NSRange(location: start + prefix, length: text.utf16.count - prefix)
        if changed.length > 0 {
            guard field.select(changed), matches(text, selecting: changed.length) else { return false }
        }
        if changed.length > 0 || index < words.endIndex {
            guard field.replaceSelection(with: String(words[index...])), matches(words) else { return false }
        }
        text = words
        interrupted = false
        return true
    }
}

@MainActor
func withTemporaryPaste(_ text: String, on board: NSPasteboard, perform: () async -> Bool) async -> Bool {
    let original = board.changeCount
    var snapshot = [NSPasteboardItem]()
    for source in board.pasteboardItems ?? [] {
        let item = NSPasteboardItem()
        for type in source.types {
            guard let data = source.data(forType: type), item.setData(data, forType: type) else { return false }
        }
        snapshot.append(item)
    }

    let item = NSPasteboardItem()
    guard item.setString(text, forType: .string),
          item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
          board.changeCount == original else { return false }

    board.prepareForNewContents(with: .currentHostOnly)
    let wrote = board.writeObjects([item])
    let ours = board.changeCount
    let result = wrote ? await perform() : false
    if board.changeCount == ours {
        board.prepareForNewContents(with: .currentHostOnly)
        if !snapshot.isEmpty { board.writeObjects(snapshot) }
    }
    return result
}
