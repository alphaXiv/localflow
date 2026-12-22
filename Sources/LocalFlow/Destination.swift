import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
struct Destination: DraftField {
    private let field: AXUIElement
    private let pid: pid_t
    private let selection: CFRange?
    let characterCount: Int?
    private let selectedText: String?
    /// `unreadable` fields take typed text and never show it back: Ghostty's terminal, VS Code's editor.
    private enum Input { case selection, typing, unreadable, protected }
    private let input: Input

    var secure: Bool { input == .protected }

    private static func read(_ name: String, in element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func selectedRange(_ value: CFTypeRef?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0,
              range.length >= 0, range.location < NSNotFound - range.length else { return nil }
        return range
    }

    private static func writable(_ name: String, in field: AXUIElement) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(field, name as CFString, &result) == .success && result.boolValue
    }

    private static var switched = Set<NSRunningApplication>()

    /// Turns a browser's accessibility tree back off where LocalFlow turned it on.
    static func releaseSwitched() {
        // VoiceOver relies on the same switch and leaves no sign of having set it.
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        for owner in switched where !owner.isTerminated {
            let app = AXUIElementCreateApplication(owner.processIdentifier)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    /// The front window of an app that has not published its focus yet, and whether Chromium is now building the tree that holds it.
    /// Firefox builds one too, but leaves out the field that had the focus before.
    static func windowAwaitingFocus() -> (window: AXUIElement, building: Bool)? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let owner = NSWorkspace.shared.frontmostApplication,
              owner.processIdentifier != getpid() else { return nil }
        let app = AXUIElementCreateApplication(owner.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var focus: CFTypeRef?
        let answer = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focus)
        guard let value = read(kAXFocusedWindowAttribute, in: app), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }

        let contents = owner.bundleURL?.appendingPathComponent("Contents").path ?? ""
        // Without its tree, Firefox and its relatives say that the window itself has the focus.
        let gecko = focus.map { CFEqual($0, value) } == true && FileManager.default.fileExists(atPath: contents + "/MacOS/XUL")
        guard answer == .noValue || gecko else { return nil }

        // Chromium builds its tree two seconds after the last request, so ask once.
        var building = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        if !building {
            // Browsers answer only to the attribute other apps read as VoiceOver running, so it goes to them alone.
            let chromium = (try? FileManager.default.contentsOfDirectory(atPath: contents + "/Frameworks"))?
                .contains { $0.hasSuffix(" Framework.framework") } == true

            if chromium || gecko {
                // A switch found off is LocalFlow's to turn back off. One found on belongs to VoiceOver or another tool.
                if read("AXEnhancedUserInterface", in: app) as? Bool == false { switched.insert(owner) }
                // Chrome honors this and still reports an error.
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            building = chromium
        }
        return (value as! AXUIElement, building)
    }

    static func focused(in window: AXUIElement? = nil) -> Destination? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let owner = NSWorkspace.shared.frontmostApplication,
              owner.processIdentifier != getpid() else { return nil }
        let pid = owner.processIdentifier
        let destination = resolve(pid: pid, bundleID: owner.bundleIdentifier, in: window,
                                  canSet: writable, read: read)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return destination
    }

    static func resolve(pid: pid_t, bundleID: String? = nil, in originalWindow: AXUIElement? = nil,
                        canSet: (String, AXUIElement) -> Bool,
                        read: (String, AXUIElement) -> CFTypeRef?) -> Destination? {
        func element(_ name: String, in parent: AXUIElement) -> AXUIElement? {
            guard let ref = read(name, parent), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return (ref as! AXUIElement)
        }

        func showsText(_ element: AXUIElement, depth: Int = 0) -> Bool {
            let children = read(kAXChildrenAttribute, element) as? [AXUIElement] ?? []
            return children.contains { child in
                read(kAXRoleAttribute, child) as? String == kAXStaticTextRole || (depth < 3 && showsText(child, depth: depth + 1))
            }
        }

        @MainActor func editor(for focus: AXUIElement) -> Destination? {
            var field = focus
            for _ in 0..<8 {
                AXUIElementSetMessagingTimeout(field, 0.2)
                if read(kAXSubroleAttribute, field) as? String == kAXSecureTextFieldSubrole
                    || read("AXProtectedContent", field) as? Bool == true {
                    return Destination(field: field, pid: pid, selection: nil, characterCount: nil,
                                       selectedText: nil, input: .protected)
                }
                guard read(kAXEnabledAttribute, field) as? Bool != false,
                      read("AXReadOnly", field) as? Bool != true else { return nil }

                let role = read(kAXRoleAttribute, field) as? String
                if role == "AXWebArea" || role == kAXWindowRole || role == kAXApplicationRole { return nil }
                let standard = role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole
                if !standard, CFEqual(field, focus),
                   let parent = element("AXEditableAncestor", in: field) ?? element("AXHighestEditableAncestor", in: field),
                   !CFEqual(parent, field) {
                    field = parent
                    continue
                }

                var range = selectedRange(read(kAXSelectedTextRangeAttribute, field))
                if role == kAXTextAreaRole, bundleID == "com.mitchellh.ghostty",
                   read(kAXHelpAttribute, field) as? String == "Terminal content area" {
                    guard read(kAXFocusedAttribute, field) as? Bool == true, range?.length == 0 else { return nil }
                    return Destination(field: field, pid: pid, selection: range,
                                       characterCount: read(kAXNumberOfCharactersAttribute, field) as? Int,
                                       selectedText: nil, input: .unreadable)
                }

                let editable = read("AXEditable", field) as? Bool
                let replace = canSet(kAXSelectedTextAttribute, field)
                if standard || (role != kAXStaticTextRole && range != nil && (editable == true || replace)) {
                    var names: CFArray?
                    AXUIElementCopyAttributeNames(field, &names)
                    let web = (names as? [String])?.contains("AXEditableAncestor") == true
                        || element("AXEditableAncestor", in: field) != nil
                    guard editable != false, (replace && !web) || editable == true || canSet(kAXValueAttribute, field)
                    else { return nil }

                    var count = read(kAXNumberOfCharactersAttribute, field) as? Int
                    if count == nil {
                        count = (read(kAXValueAttribute, field) as? String)?.utf16.count
                    }
                    // An empty AccessKit editor can omit its selection until the first input event.
                    if range == nil, count == 0, read(kAXFocusedAttribute, field) as? Bool == true,
                       canSet(kAXSelectedTextRangeAttribute, field) {
                        range = CFRange(location: 0, length: 0)
                    }

                    // Empty rich editors can expose a synthetic newline and a placeholder.
                    if range?.location == 0, range?.length == 0, let n = count, (1...1024).contains(n),
                       let value = read(kAXValueAttribute, field) as? String, value.hasSuffix("\n") {
                        let prompt = String(value.dropLast())
                        let named = prompt == read(kAXPlaceholderValueAttribute, field) as? String
                            || prompt == read(kAXDescriptionAttribute, field) as? String
                        // A placeholder that animates matches no attribute, but the editor has no text element for it.
                        if prompt.isEmpty ? web : (named || (web && !showsText(field))) { count = 0 }
                    }
                    var selected: String?
                    if let range, range.length > 0 {
                        let span = NSRange(location: range.location, length: range.length)
                        selected = read(kAXSelectedTextAttribute, field) as? String
                            ?? string(in: span, of: field, count: count)
                    }
                    // VS Code's editor is a proxy without width that stays empty whatever is typed.
                    var frame = CGRect.null
                    let proxy = web && read("AXFrame", field).map {
                        CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cgRect, &frame)
                    } == true && frame.width == 0

                    return Destination(field: field, pid: pid, selection: range, characterCount: count, selectedText: selected,
                                       input: proxy ? .unreadable : web || !replace ? .typing : .selection)
                }
                guard let parent = element(kAXParentAttribute, in: field), !CFEqual(parent, field) else { return nil }
                field = parent
            }
            return nil
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if let originalWindow, element(kAXFocusedWindowAttribute, in: app) != originalWindow { return nil }

        if let field = element(kAXFocusedUIElementAttribute, in: app),
           originalWindow == nil || element(kAXWindowAttribute, in: field) == originalWindow,
           let direct = editor(for: field) {
            return direct
        }

        // Web content can belong to another process. Only accept a focus tied to the front window.
        guard let window = element(kAXFocusedWindowAttribute, in: app),
              originalWindow == nil || originalWindow == window else { return nil }
        for root in [AXUIElementCreateSystemWide(), window] {
            guard let field = element(kAXFocusedUIElementAttribute, in: root),
                  let owner = element(kAXWindowAttribute, in: field), CFEqual(owner, window),
                  read(kAXFocusedAttribute, field) as? Bool != false else { continue }
            if let resolved = editor(for: field) { return resolved }
        }
        return nil
    }

    enum Delivery { case inserted, posted, changed, unconfirmed }

    private func refocused() -> Destination? {
        guard !secure, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focused(), current.pid == pid, current.input == input,
              CFEqual(current.field, field) else { return nil }
        return current
    }

    private var stillFocused: Bool {
        guard let current = refocused(), current.characterCount == characterCount else { return false }
        if let selection {
            guard current.selection?.location == selection.location,
                  current.selection?.length == selection.length else { return false }
            if selection.length == 0 { return true }
            guard let selectedText, let actual = current.selectedText, selectedText.utf16.count == selection.length else {
                return false
            }
            return selectedText.utf16.elementsEqual(actual.utf16)
        }
        return current.selection == nil && characterCount == 0
    }

    var wordsContext: DictationWords.Context {
        guard !secure, let selection, selection.location > 0, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.selectedRange(Self.read(kAXSelectedTextRangeAttribute, in: field)),
              current.location == selection.location, current.length == selection.length else { return .init() }

        let length = min(current.location, 32)
        var range = CFRange(location: current.location - length, length: length)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                          parameter, &value) == .success,
              let preceding = value as? String, preceding.utf16.count == length else { return .init() }
        return .init(beforeCaret: preceding)
    }

    /// `atEnd` when no text follows the caret on its line.
    var trailingCaret: (bounds: NSRect, atEnd: Bool)? {
        guard let current = refocused(), var selection = current.selection, selection.length == 0,
              let primary = NSScreen.screens.first else { return nil }
        let end = selection.location
        // Chromium counts line breaks in its length but not in its selection, so only the text shows where it ends.
        var one = CFRange(location: end, length: 1)
        var next: CFTypeRef?
        let reading = AXValueCreate(.cfRange, &one).map {
            AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString, $0, &next)
        }
        var atEnd = end == current.characterCount || reading == .noValue || ["", "\n"].contains(next as? String)

        func bounds(_ attribute: String, _ parameter: CFTypeRef?) -> CGRect? {
            var value: CFTypeRef?
            var rect = CGRect.zero
            guard let parameter,
                  AXUIElementCopyParameterizedAttributeValue(field, attribute as CFString, parameter, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cgRect, &rect), (4...160).contains(rect.height) else { return nil }
            return rect
        }

        // TextKit can report an empty range a full line above its insertion point.
        var previous = end > 0 ? CFRange(location: end - 1, length: 1) : selection
        let range = kAXBoundsForRangeParameterizedAttribute
        let marker = Self.read("AXSelectedTextMarkerRange", in: field).flatMap { bounds("AXBoundsForTextMarkerRange", $0) }
        var result = marker.flatMap { $0.width <= 2 ? $0 : nil } ?? bounds(range, AXValueCreate(.cfRange, &previous))
        if result == nil, end > 0 {
            result = bounds(range, AXValueCreate(.cfRange, &selection))
        }
        if result == nil, input == .typing, end > 0, atEnd {
            result = singleLineEnd(length: end)
        }

        // Chromium gives a line without text no caret, only the box around it.
        if result == nil, input == .typing, end == 0 || atEnd {
            var line = marker
            if line.map({ $0.height > 32 }) != false {
                // That box is the whole field. A short one centers its only line, a tall one pads its first.
                line = nil
                var whole = CGRect.zero
                if end == 0, let frame = Self.read("AXFrame", in: field), CFGetTypeID(frame) == AXValueGetTypeID(),
                   AXValueGetValue(frame as! AXValue, .cgRect, &whole), whole.height >= 18 {
                    let centered = (whole.height - 18) / 2
                    let padding = min(centered, 10)
                    let top = whole.height <= 52 ? centered : padding
                    line = CGRect(x: whole.minX + padding, y: whole.minY + top, width: 0, height: 18)
                }
            }
            if let line {
                result = CGRect(x: line.minX, y: line.minY, width: 0, height: line.height)
                atEnd = true
            }
        }
        guard var rect = result else { return nil }

        var top = CGPoint.zero
        if end == 0, let origin = Self.read(kAXPositionAttribute, in: field),
           CFGetTypeID(origin) == AXValueGetTypeID(), AXValueGetValue(origin as! AXValue, .cgPoint, &top),
           rect.minY < top.y, rect.maxY >= top.y {
            rect.origin.y += rect.height
        }
        rect.origin.y = primary.frame.maxY - rect.maxY
        return (rect, atEnd)
    }

    // A browser can expose the rendered line before it exposes character positions.
    private func singleLineEnd(length: Int) -> CGRect? {
        var node = field
        for _ in 0..<4 {
            var count = 0
            guard AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count) == .success,
                  count == 1, let child = (Self.read(kAXChildrenAttribute, in: node) as? [AXUIElement])?.first,
                  let role = Self.read(kAXRoleAttribute, in: child) as? String else { return nil }
            if role == kAXGroupRole || role == "AXParagraph" {
                node = child
                continue
            }

            var position = CGPoint.zero
            var size = CGSize.zero
            guard role == kAXStaticTextRole, let text = Self.read(kAXValueAttribute, in: child) as? String,
                  text.utf16.count == length, !text.contains("\n"),
                  let origin = Self.read(kAXPositionAttribute, in: child), CFGetTypeID(origin) == AXValueGetTypeID(),
                  AXValueGetValue(origin as! AXValue, .cgPoint, &position),
                  let extent = Self.read(kAXSizeAttribute, in: child), CFGetTypeID(extent) == AXValueGetTypeID(),
                  AXValueGetValue(extent as! AXValue, .cgSize, &size), size.width > 0,
                  (8...28).contains(size.height) else { return nil }
            return CGRect(x: position.x + size.width, y: position.y, width: 0, height: size.height)
        }
        return nil
    }

    func makeDraft() -> LiveDraft? {
        guard !secure, input != .unreadable, let selection, selection.length == 0,
              let characterCount, selection.location <= characterCount,
              Self.writable(kAXSelectedTextRangeAttribute, in: field),
              input != .typing || CGPreflightPostEventAccess() else {
            return nil
        }
        var names: CFArray?
        AXUIElementCopyParameterizedAttributeNames(field, &names)
        if (names as? [String])?.contains(kAXStringForRangeParameterizedAttribute) != true {
            guard Self.read(kAXValueAttribute, in: field) is String else { return nil }
        }
        return LiveDraft(field: self, start: selection.location, originalCount: characterCount)
    }

    private static func string(in range: NSRange, of field: AXUIElement, count: Int?) -> String? {
        if range.length == 0 { return "" }
        guard let count, NSMaxRange(range) <= count else { return nil }
        var owned = CFRange(location: range.location, length: range.length)
        var value: CFTypeRef?
        if let parameter = AXValueCreate(.cfRange, &owned),
           AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                       parameter, &value) == .success,
           let text = value as? String, text.utf16.count == range.length { return text }

        guard let full = Self.read(kAXValueAttribute, in: field) as? NSString, full.length == count else { return nil }
        return full.substring(with: range)
    }

    func snapshot(in range: NSRange) -> (count: Int?, selection: NSRange?, text: String?)? {
        guard let current = refocused() else { return nil }
        let selected = current.selection.map { NSRange(location: $0.location, length: $0.length) }
        let text = Self.string(in: range, of: field, count: current.characterCount)
        return (current.characterCount, selected, text)
    }

    func select(_ range: NSRange, last: Int) async -> Bool {
        // Chromium reads an offset at the end of a block as the start of the next one, so a selection
        // set to end there takes the break with it. The keyboard extends over the last character instead.
        let reach = input == .typing && Self.read("ChromeAXNodeId", in: field) != nil ? last : 0
        let short = NSRange(location: range.location, length: range.length - reach)
        var selection = CFRange(location: short.location, length: short.length)
        guard let value = AXValueCreate(.cfRange, &selection),
              AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success else {
            return false
        }
        guard reach > 0 else { return true }

        // A key reaches the page by another road and can overtake the selection it extends.
        let deadline = ContinuousClock.now + .milliseconds(650)
        while snapshot(in: NSRange())?.selection != short {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }

        guard CGPreflightPostEventAccess(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .privateState) else { return false }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: down) else {
                return false
            }
            event.flags = .maskShift
            event.postToPid(pid)
        }
        return true
    }

    func replaceSelection(with text: String) -> AXError {
        if input == .selection {
            return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
        }

        // Web editors can acknowledge AXSelectedText without delivering an input event.
        guard !secure, CGPreflightPostEventAccess(), !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              text.rangeOfCharacter(from: .newlines) == nil,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let source = CGEventSource(stateID: .privateState) else { return .notImplemented }
        let key = CGKeyCode(text.isEmpty ? kVK_Delete : kVK_ANSI_A)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            return .notImplemented
        }
        let units = Array(text.utf16)
        for event in [down, up] {
            event.flags = []
            if !units.isEmpty { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            event.postToPid(pid)
        }
        return .success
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

    func insert(_ text: String, pasteOnly: Bool = false) async -> Delivery {
        guard !text.isEmpty, stillFocused else { return .changed }
        // Ghostty reports screen coordinates and VS Code reports nothing, so only send a single final line.
        if input == .unreadable {
            return replaceSelection(with: text) == .success ? .posted : .changed
        }
        let start = selection?.location ?? 0
        if !pasteOnly, selection != nil {
            let result = replaceSelection(with: text)
            if result == .success || result == .cannotComplete {
                return await landing(of: text, from: start) != nil ? .inserted : .unconfirmed
            }
            guard result == .notImplemented || result == .attributeUnsupported else { return .unconfirmed }
        }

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
            return await self.landing(of: text, from: start) != nil
        }
        if sent { return inserted ? .inserted : .unconfirmed }
        return stillFocused ? .unconfirmed : .changed
    }
}

@MainActor
protocol DraftField {
    func snapshot(in range: NSRange) -> (count: Int?, selection: NSRange?, text: String?)?
    /// Selects `range`, whose last character is `last` UTF-16 units long.
    func select(_ range: NSRange, last: Int) async -> Bool
    func replaceSelection(with text: String) -> AXError
}

extension DraftField {
    /// Waits for `text` to end at the caret, then returns where it starts, how long the rest of the field is,
    /// and how far the field's text runs ahead of its selection.
    /// An editor can drop a placeholder or an empty line's break under the first words, so only the caret locates them.
    func landing(of text: String, from start: Int) async -> (start: Int, count: Int, drift: Int)? {
        let length = text.utf16.count
        let deadline = ContinuousClock.now + .milliseconds(650)
        repeat {
            guard let glance = snapshot(in: NSRange()) else { return nil }
            let caret = glance.selection ?? NSRange(location: start + length, length: 0)
            if caret.length == 0, caret.location >= length, let count = glance.count, count >= caret.location {
                // WebKit counts a break between paragraphs twice in its text and once in its selection.
                let begin = caret.location - length
                let nearby = NSRange(location: begin, length: min(length + 32, count - begin))
                guard let current = snapshot(in: nearby) else { return nil }
                // An edit can arrive between a snapshot's caret and its text, so the caret has to hold still around them.
                if current.selection == glance.selection, current.count == count,
                   let after = snapshot(in: NSRange()), after.selection == glance.selection, after.count == count,
                   let found = (current.text as NSString?)?.range(of: text, options: .literal), found.location != NSNotFound {
                    return (begin, count - length, found.location)
                }
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        } while true
    }
}

@MainActor
final class LiveDraft {
    enum State { case active, editing, preview, interrupted }

    private let field: any DraftField
    /// The caret and the field's length before the draft.
    private let empty: (start: Int, count: Int, drift: Int)
    /// The same once the field holds words, as `landing` found them.
    private var filled: (start: Int, count: Int, drift: Int)
    private(set) var text = ""
    private(set) var state = State.active
    private var onUnconfirmedCancel: (() -> Void)?

    init(field: any DraftField, start: Int, originalCount: Int) {
        self.field = field
        empty = (start, originalCount, 0)
        filled = empty
    }

    private func matches(_ words: String, selecting suffix: Int = 0, afterEdit: Bool = false) async -> Bool {
        let home = words.isEmpty ? empty : filled
        let owned = NSRange(location: home.start, length: words.utf16.count)
        let expected = NSRange(location: NSMaxRange(owned) - suffix, length: suffix)
        let deadline = ContinuousClock.now + .milliseconds(650)
        repeat {
            let shown = NSRange(location: owned.location + home.drift, length: owned.length)
            guard let current = field.snapshot(in: shown) else { return false }
            if current.count == home.count + owned.length, current.selection == expected,
               current.text?.utf16.elementsEqual(words.utf16) == true { return true }

            // A missing attribute can be transient. A known change before our edit is a hard stop.
            if !afterEdit {
                if let count = current.count, count != home.count + owned.length { return false }
                if let selection = current.selection, selection != expected { return false }
                if let text = current.text, !text.utf16.elementsEqual(words.utf16) { return false }
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        } while true
    }

    func cancel(ifUnconfirmed: @escaping () -> Void = {}) {
        guard onUnconfirmedCancel == nil else { return }
        onUnconfirmedCancel = ifUnconfirmed
        switch state {
        case .interrupted: ifUnconfirmed()
        case .active where !text.isEmpty: Task { await update("") }
        default: break
        }
    }

    private func selectSuffix(_ length: Int) async -> Bool {
        let range = NSRange(location: filled.start + text.utf16.count - length, length: length)
        guard await field.select(range, last: text.last?.utf16.count ?? 0) else { return false }
        return await matches(text, selecting: length, afterEdit: true)
    }

    @discardableResult
    func update(_ words: String) async -> Bool {
        guard state == .active, onUnconfirmedCancel == nil || words.isEmpty else { return false }
        // A chat may have already sent and cleared the last confirmed draft.
        if text.utf16.elementsEqual(words.utf16) { return true }

        state = .editing
        defer {
            if state == .editing {
                state = .interrupted
                onUnconfirmedCancel?()
            }
        }
        guard await matches(text) else { return false }

        // Accessibility counts UTF-16 units. Never select just part of a grapheme.
        var prefix = 0
        var index = words.startIndex
        for character in text {
            guard index < words.endIndex, character.utf16.elementsEqual(words[index].utf16) else { break }
            prefix += character.utf16.count
            words.formIndex(after: &index)
        }

        let removed = text.utf16.count - prefix
        if removed > 0, !(await selectSuffix(removed)) { return false }

        // Esc can arrive while the editor is publishing the selection.
        let next = onUnconfirmedCancel == nil ? words : ""
        if next.isEmpty, prefix > 0, !(await selectSuffix(text.utf16.count)) { return false }

        if !next.utf16.elementsEqual(text.utf16) {
            let result = field.replaceSelection(with: next.isEmpty ? "" : String(words[index...]))
            if result == .attributeUnsupported || result == .notImplemented {
                if text.isEmpty { state = .preview }
                return false
            }
            guard result == .success || result == .cannotComplete else { return false }
            if text.isEmpty {
                guard let home = await field.landing(of: next, from: empty.start) else { return false }
                filled = home
            } else if !(await matches(next, afterEdit: true)) {
                return false
            }
        }
        text = next
        state = .active
        if onUnconfirmedCancel != nil, !next.isEmpty { return await update("") }
        return true
    }
}

@MainActor
func withTemporaryPaste(_ text: String, on board: NSPasteboard, perform: () async -> Bool) async -> Bool {
    // An offer still standing holds the clipboard that has to come back.
    PasteOffer.current?.withdraw()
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
