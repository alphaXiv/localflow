import SwiftUI

/// The names and words that are always written one way.
struct YourWords: View {
    @Binding var list: String
    @State private var entry = ""
    @State private var hovered: String?
    @State private var position = ScrollPosition(idType: String.self)
    /// Whether more words lie above and below the ones in sight.
    @State private var hides = [false, false]
    /// A word, or empty for the field.
    @FocusState private var focused: String?
    @Environment(\.colorScheme) private var scheme

    private var words: [String] { DictationWords.entries(in: list) }

    var body: some View {
        HStack(spacing: 8) {
            TextField("Add a name or word", text: $entry)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($focused, equals: "")
                .onSubmit(add)
            Button("Add", action: add)
        }
        .controlSize(.large)
        Text("LocalFlow always writes these your way.").font(.callout).foregroundStyle(.secondary)

        if !words.isEmpty {
            ScrollView {
                Rows { ForEach(words, id: \.self, content: chip) }
                    .scrollTargetLayout()
                    .padding(.top, 8).padding(.bottom, 13)
            }
            .scrollPosition($position)
            .scrollBounceBehavior(.basedOnSize)
            .contentMargins(.horizontal, 14, for: .scrollContent)
            .onScrollGeometryChange(for: [Bool].self) { [$0.visibleRect.minY > 2, $0.contentSize.height - $0.visibleRect.maxY > 2] } action: { hides = $1 }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(hides[0] ? 0 : 1), .black], startPoint: .top, endPoint: .bottom).frame(height: 30)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(hides[1] ? 0 : 1)], startPoint: .top, endPoint: .bottom).frame(height: 30)
                }
            }
            .frame(maxHeight: 191)
            .padding(.horizontal, -14).padding(.top, -3).padding(.bottom, -11)
        }
    }

    private func chip(_ word: String) -> some View {
        let isFocused = focused == word
        let fill = scheme == .dark ? [Color(white: 0.30), Color(white: 0.24)] : [.white, Color(white: 0.955)]
        let edge = isFocused ? Color(nsColor: Look.teal) : .black.opacity(scheme == .dark ? 0.6 : 0.26)

        return Text(word)
            .lineLimit(1)
            .padding(.horizontal, 11).frame(height: 26)
            .background(LinearGradient(colors: fill, startPoint: .top, endPoint: .bottom), in: Capsule())
            .background(edge, in: Capsule().inset(by: isFocused ? -2.5 : -0.5))
            .overlay(alignment: .topTrailing) {
                if isFocused || hovered == word {
                    Button { remove(word) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 17, height: 17).background(Color(white: 0.34), in: Circle())
                    }
                    .buttonStyle(.plain).focusable(false).offset(x: 6, y: -6)
                }
            }
            .onHover { isInside in
                if isInside { hovered = word } else if hovered == word { hovered = nil }
            }
            .focusable(interactions: .edit)
            .focused($focused, equals: word)
            .focusEffectDisabled()
            .onKeyPress(keys: [.delete, .deleteForward, .leftArrow, .rightArrow]) { press in
                let next = words.firstIndex(of: word)! + (press.key == .leftArrow ? -1 : 1)
                if press.key == .delete || press.key == .deleteForward {
                    remove(word)
                } else if words.indices.contains(next) {
                    focused = words[next]
                }
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel(word)
            .accessibilityAction(named: "Remove") { remove(word) }
    }

    private func add() {
        let word = entry.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty else { return }
        list = DictationWords.adding(word, to: list)
        entry = ""
        position.scrollTo(id: word)
    }

    private func remove(_ word: String) {
        let index = words.firstIndex(of: word)!
        let others = words.filter { $0 != word }
        list = others.joined(separator: "\n")
        focused = others.isEmpty ? "" : others[min(index, others.count - 1)]
    }
}

/// Lays its views out like words in a paragraph.
private struct Rows: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let frames = frames(of: subviews, within: width)
        return CGSize(width: width.isFinite ? width : frames.map(\.maxX).max() ?? 0, height: frames.last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(of: subviews, within: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(of subviews: Subviews, within width: CGFloat) -> [CGRect] {
        var corner = CGPoint.zero
        return subviews.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if corner.x > 0, corner.x + size.width > width {
                corner = CGPoint(x: 0, y: corner.y + size.height + 7)
            }
            defer { corner.x += size.width + 6 }
            return CGRect(origin: corner, size: size)
        }
    }
}
