import CoreGraphics
import Foundation

/// 原图物理像素坐标，左上角为原点。绘制和滤镜取样使用同一范围，包含所有与框相交的像素。
struct SolidRedaction: Equatable {
    let pixels: CGRect
    var color: RGBAColor

    init?(_ item: Annotation, scale: CGFloat) {
        guard case .solidRedaction(let box) = item.payload, !box.isEmpty, scale > 0 else { return nil }
        pixels = box.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        color = item.style.redactionColor
    }

    func fill(in ctx: CGContext, scale: CGFloat) {
        ctx.setAlpha(1)
        ctx.setBlendMode(.copy)
        ctx.setShouldAntialias(false)
        ctx.setFillColor(color.cgColor)
        ctx.fill(pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)))
    }
}

/// 马赛克、毛玻璃、荧光笔和水印不能从遮挡区把原始颜色带到框外。
/// 直接替换采样点，不修改编辑源图，拖动时也不需要再拷贝整幅屏幕。
struct AnnotationPixels {
    let base: PixelSampler
    private(set) var masks: [SolidRedaction]

    init(_ base: PixelSampler, masks: [SolidRedaction]) {
        self.base = base
        self.masks = masks
        // 滤镜的 RGB 缓冲沿用原图色域，工具栏色值是 sRGB。
        let space = base.samplingColorSpace
        guard !masks.isEmpty, !CFEqual(space, ColorSpaces.sRGB) else { return }
        for i in masks.indices {
            let color = masks[i].color
            guard color != RGBAColor(0, 0, 0), color != RGBAColor(255, 255, 255),
                  let c = color.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil)?.components,
                  c.count >= 3 else { continue }
            func byte(_ v: CGFloat) -> UInt8 { UInt8(min(255, max(0, (v * 255).rounded()))) }
            self.masks[i].color = RGBAColor(byte(c[0]), byte(c[1]), byte(c[2]))
        }
    }

    /// 大量隐码框叠加长条滤镜时，每行只筛选一次，保留遮挡的先后顺序。
    func row(_ y: Int) -> Self {
        guard masks.count > 2 else { return self }
        let py = CGFloat(min(base.height - 1, max(0, y)))
        var row = self
        row.masks = masks.filter { py >= $0.pixels.minY && py < $0.pixels.maxY }
        return row
    }

    func sampleRGB(px: Int, py: Int) -> (Int, Int, Int) {
        if !masks.isEmpty {
            // 马赛克格子的中心四舍五入后可能恰好越界，先按底图采样器的规则钳回。
            let p = CGPoint(x: min(base.width - 1, max(0, px)), y: min(base.height - 1, max(0, py)))
            for mask in masks.reversed() where mask.pixels.contains(p) {
                return (Int(mask.color.r), Int(mask.color.g), Int(mask.color.b))
            }
        }
        return base.sampleRGB(px: px, py: py)
    }
}
