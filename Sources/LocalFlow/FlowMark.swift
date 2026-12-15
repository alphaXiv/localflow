import SwiftUI

struct FlowMark: View {
    var body: some View {
        GeometryReader { size in
            let unit = size.size.width / 100
            let tile = RoundedRectangle(cornerRadius: 22 * unit, style: .continuous)
            tile.fill(LinearGradient(colors: [Color(red: 0.22, green: 0.84, blue: 0.68),
                                               Color(red: 0.02, green: 0.54, blue: 0.46),
                                               Color(red: 0.01, green: 0.31, blue: 0.34)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    HStack(spacing: 5 * unit) {
                        ForEach(Array([20.0, 44, 64, 36, 18].enumerated()), id: \.offset) { _, height in
                            Capsule().fill(.white).frame(width: 8 * unit, height: height * unit)
                        }
                    }
                    .shadow(color: .black.opacity(0.2), radius: 2 * unit, y: 2 * unit)
                }
                .overlay(tile.strokeBorder(.white.opacity(0.28), lineWidth: 1.4 * unit))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
