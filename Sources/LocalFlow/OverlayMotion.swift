import Foundation

struct OverlayPose: Equatable {
    var frame: CGRect
    var opacity: CGFloat = 1
    var controls: CGFloat = 0
    var processing: CGFloat = 0
}

struct OverlayMotion {
    enum Action { case appear, collect, dock, process, card, dismiss }

    let action: Action
    let from: OverlayPose
    let to: OverlayPose
    let start: TimeInterval
    let reduced: Bool

    var duration: TimeInterval {
        if reduced { return 0.09 }
        switch action {
        case .appear: return 0.18
        case .collect: return 0.12
        case .dock: return 0.31
        case .process: return 0.19
        case .card: return 0.20
        case .dismiss: return 0.12
        }
    }

    func sample(at time: TimeInterval) -> OverlayPose {
        let elapsed = max(0, time - start)
        if elapsed >= duration { return to }

        func eased(_ interval: TimeInterval, delay: TimeInterval = 0) -> CGFloat {
            let remaining = 1 - min(1, max(0, (elapsed - delay) / interval))
            return 1 - remaining * remaining * remaining
        }

        func blend(_ a: CGFloat, _ b: CGFloat, _ amount: CGFloat) -> CGFloat {
            a + (b - a) * amount
        }

        let t = eased(duration)
        let opacity = blend(from.opacity, to.opacity, t)
        if reduced {
            var result = to
            result.opacity = opacity
            return result
        }

        let travel = action == .dock ? eased(0.24) : t
        let x = blend(from.frame.midX, to.frame.midX, travel)
        let y = blend(from.frame.midY, to.frame.midY, travel)
        let size = action == .process ? eased(0.13, delay: 0.06) : t
        var width = blend(from.frame.width, to.frame.width, size)
        var height = blend(from.frame.height, to.frame.height, size)
        var controls = blend(from.controls, to.controls, size)

        if action == .dock {
            // Change axes while the capsule is circular, including on very short drags.
            let gather = eased(0.08)
            let open = eased(0.15, delay: 0.16)
            width = blend(blend(from.frame.width, 30, gather), to.frame.width, open)
            height = blend(blend(from.frame.height, 30, gather), to.frame.height, open)
            controls = blend(from.controls * (1 - gather), to.controls, open)
        }

        return OverlayPose(frame: CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height),
                           opacity: opacity, controls: controls,
                           processing: blend(from.processing, to.processing, t))
    }
}
