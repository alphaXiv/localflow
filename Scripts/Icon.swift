import SwiftUI

@main
struct Icon {
    @MainActor static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let side = CGFloat(size * scale)
                let tile = FlowMark().padding(side * 0.09).frame(width: side, height: side)
                let image = ImageRenderer(content: tile)
                guard let cgImage = image.cgImage,
                      let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
                try png.write(to: folder.appending(path: name))
            }
        }
    }
}
