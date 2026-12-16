import Foundation

struct OverlayPose: Equatable {
    var frame: CGRect
    var opacity: CGFloat = 1
}

struct OverlayMotion {
    enum Action { case card, dismiss }

    let action: Action
    let from: OverlayPose
    let to: OverlayPose
    let start: TimeInterval
    let reduced: Bool

    var duration: TimeInterval {
        if reduced { return 0.09 }
        switch action {
        case .card: return 0.20
        case .dismiss: return 0.12
        }
    }

    func sample(at time: TimeInterval) -> OverlayPose {
        let elapsed = max(0, time - start)
        if elapsed >= duration { return to }

        func blend(_ a: CGFloat, _ b: CGFloat, _ amount: CGFloat) -> CGFloat {
            a + (b - a) * amount
        }

        let remaining = 1 - elapsed / duration
        let t = 1 - remaining * remaining * remaining
        let opacity = blend(from.opacity, to.opacity, t)
        if reduced { return OverlayPose(frame: to.frame, opacity: opacity) }

        let width = blend(from.frame.width, to.frame.width, t)
        let height = blend(from.frame.height, to.frame.height, t)
        return OverlayPose(frame: CGRect(x: blend(from.frame.midX, to.frame.midX, t) - width / 2,
                                         y: blend(from.frame.midY, to.frame.midY, t) - height / 2,
                                         width: width, height: height),
                           opacity: opacity)
    }
}
