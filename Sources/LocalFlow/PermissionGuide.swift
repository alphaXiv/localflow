import AppKit
import IOKit.hidsystem
import SwiftUI

@MainActor
final class PermissionGuide: NSPanel {
    enum Permission {
        case shortcuts, accessibility

        var title: String {
            switch self {
            case .shortcuts: return "Input Monitoring"
            case .accessibility:
                if #available(macOS 27.3, *) { return "Accessibility" }
                if #available(macOS 27, *) { return "Device Control and Data Access" }
                return "Accessibility"
            }
        }

        var granted: Bool {
            switch self {
            case .shortcuts: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            case .accessibility: AXIsProcessTrusted()
            }
        }
    }

    private var follow: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
    }

    required init?(coder: NSCoder) { nil }

    func setCard(_ permission: Permission, icon: NSImage) {
        let card = PermissionCard(permission: permission, icon: icon) { [weak self] in self?.dismiss() }
        let view = NSHostingView(rootView: card)
        contentView = view
        setContentSize(view.fittingSize)
    }

    func show(_ permission: Permission, onGranted: @escaping @MainActor () -> Void) {
        dismiss()
        setCard(permission, icon: NSApp.applicationIconImage)

        follow = Task { [weak self] in
            var deadline = ContinuousClock.now + .seconds(8)
            var appeared = false

            while !Task.isCancelled, let self {
                if permission.granted {
                    dismiss()
                    onGranted()
                    return
                }

                if ContinuousClock.now >= deadline {
                    dismiss()
                    return
                }

                // A drop can open an authentication sheet before macOS grants access.
                if appeared && !isVisible {
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }

                if let settings = Self.settingsFrame(), let screen = NSScreen.screens.max(by: {
                    $0.frame.intersection(settings).area < $1.frame.intersection(settings).area
                }), let origin = Self.origin(for: frame.size, settings: settings, visible: screen.visibleFrame, permission: permission) {
                    if !appeared {
                        let rise: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 10
                        setFrameOrigin(CGPoint(x: origin.x, y: origin.y - rise))
                        alphaValue = 0
                        orderFrontRegardless()
                        await NSAnimationContext.runAnimationGroup { context in
                            context.duration = 0.18
                            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            animator().setFrameOrigin(origin)
                            animator().alphaValue = 1
                        }
                        appeared = true
                        deadline = .now + .seconds(60)
                    } else if frame.origin != origin {
                        setFrameOrigin(origin)
                    }
                } else if appeared {
                    dismiss()
                    return
                }

                try? await Task.sleep(for: .milliseconds(180))
            }
        }
    }

    func dismiss() {
        follow?.cancel()
        follow = nil
        orderOut(nil)
        contentView = nil
    }

    private static func settingsFrame() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.systempreferences",
              let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                  as? [[String: Any]] else { return nil }

        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 500, rect.height >= 400 else { continue }
            return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }

    static func origin(for size: CGSize, settings: CGRect, visible: CGRect,
                       permission: Permission) -> CGPoint? {
        let listBottom = settings.maxY - 375
        var safe = visible.insetBy(dx: 8, dy: 8)
        safe.size.height = min(safe.maxY, listBottom - 8) - safe.minY
        guard safe.size.height >= size.height, safe.width >= size.width else { return nil }

        let sidebarWidth: CGFloat = 210
        let x = settings.midX + (sidebarWidth - size.width) / 2
        let below = settings.minY - size.height - 8
        let y = permission == .shortcuts ? listBottom - size.height - 12
                                         : (below >= safe.minY ? below : settings.minY + 12)
        return CGPoint(x: min(max(x, safe.minX), safe.maxX - size.width).rounded(),
                       y: min(max(y, safe.minY), safe.maxY - size.height).rounded())
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
}

private struct PermissionCard: View {
    let permission: PermissionGuide.Permission
    let icon: NSImage
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 25, weight: .heavy))
                    .foregroundStyle(.blue)
                    .symbolEffect(.bounce.up, options: .repeat(.periodic(delay: 1.6)), isActive: !reduceMotion)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Drag the row below into \(permission.title)")
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(permission == .shortcuts ? "Turn on LocalFlow for shortcuts." : "Turn on LocalFlow for automatic paste.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close guide")
                .accessibilityLabel("Close guide")
            }

            HStack(spacing: 8) {
                Image(nsImage: icon).resizable().frame(width: 32, height: 32)
                Text("LocalFlow").fontWeight(.medium)
                Spacer()
                Text("Drag to add").font(.callout).foregroundStyle(.secondary)
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.white.opacity(colorScheme == .dark ? 0.12 : 0.7), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            .overlay(DragSource())
        }
        .padding(14)
        .frame(width: 428)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.separator))
    }

    private struct DragSource: NSViewRepresentable {
        func makeNSView(context: Context) -> AppDragView { AppDragView() }
        func updateNSView(_ view: AppDragView, context: Context) {}
    }
}

final class AppDragView: NSView, NSDraggingSource {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {}

    func draggingItem(at point: CGPoint) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        let rect = CGRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40)
        item.setDraggingFrame(rect, contents: NSApp.applicationIconImage)
        return item
    }

    override func mouseDragged(with event: NSEvent) {
        let item = draggingItem(at: convert(event.locationInWindow, from: nil))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        window?.orderOut(nil)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if operation.isEmpty { window?.orderFrontRegardless() }
    }
}
