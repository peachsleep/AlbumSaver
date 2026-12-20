import AppKit
import SwiftUI

enum Palette {
    /// 从封面取 3x3 区域平均色，提高饱和度，返回 9 个颜色（给 MeshGradient 用）
    static func mesh(from img: NSImage) -> [Color] {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return fallback }
        let n = 24
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var out: [Color] = []
        let step = n / 3
        for gy in 0..<3 { for gx in 0..<3 {
            var r = 0.0, g = 0.0, b = 0.0, c = 0.0
            for y in (gy * step)..<((gy + 1) * step) { for x in (gx * step)..<((gx + 1) * step) {
                let i = (y * n + x) * 4
                r += Double(px[i]); g += Double(px[i + 1]); b += Double(px[i + 2]); c += 1
            } }
            let ns = NSColor(red: r / c / 255, green: g / c / 255, blue: b / c / 255, alpha: 1)
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
            ns.usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &v, alpha: &a)
            out.append(Color(hue: h, saturation: min(1, s * 1.25 + 0.05), brightness: max(0.25, min(0.9, v))))
        } }
        return out
    }
    static let fallback: [Color] = Array(repeating: Color(white: 0.15), count: 9)
}
