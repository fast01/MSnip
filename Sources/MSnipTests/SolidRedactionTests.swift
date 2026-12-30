import AppKit
import ImageIO
import MSnipCore

func testSolidRedaction() {
    let rect = CGRect(x: 20, y: 16, width: 24, height: 28)
    let area = CGRect(x: 0, y: 0, width: 64, height: 64)
    var style = AnnotationStyle()
    check(style.redactionColor == RGBAColor(0, 0, 0), "纯色遮挡默认黑色")
    style.redactionColor = RGBAColor(32, 93, 141, 0)
    check(style.redactionColor.a == 255, "传入的透明度不能影响遮挡颜色")
    let encoded = try? JSONEncoder().encode(style)
    check(encoded.flatMap { try? JSONDecoder().decode(AnnotationStyle.self, from: $0) } == style, "样式编解码保留遮挡颜色")
    let mask = Annotation.makeDraft(tool: .solidRedaction, from: CGPoint(x: 44, y: 44),
        to: rect.origin, shift: false, style: style, limit: area, nextStepNumber: 1)
    check(mask.payload == .solidRedaction(rect) && mask.sourceTool == .solidRedaction && mask.handleBox == rect,
          "反向框选时遮挡范围和控制柄一致")
    check(mask.hitTest(CGPoint(x: 28, y: 25)) && mask.editableHandles().count == 8 && !mask.isTrivial,
          "遮挡中间可选，四边和四角可缩放")
    check(mask.moved(from: .zero, to: CGPoint(x: 1, y: 2), shift: false, within: area).bounds == rect.offsetBy(dx: 1, dy: 2),
          "移动遮挡不改变大小")
    check(Annotation.resizedPayload(from: mask.payload, handle: .bottomRight, to: CGPoint(x: 50, y: 52))
          == .solidRedaction(CGRect(x: 20, y: 16, width: 30, height: 36)), "缩放后仍为纯色遮挡")
    let boxes = [CGRect(x: 0, y: 0, width: 0.25, height: 0.25), CGRect(x: 0.75, y: 0.75, width: 0.25, height: 0.25)]
    for tool in [ToolKind.solidRedaction, .mosaic, .gaussianBlur] {
        var doc = AnnotationDocument()
        doc.appendRedactionBoxes(boxes, in: area, tool: tool, style: style)
        check(doc.objects.count == 2 && doc.objects.allSatisfy { $0.sourceTool == tool && $0.style == style },
              "一键隐码应使用所选模式和颜色")
        check(doc.objects[0].bounds == CGRect(x: 0, y: 46, width: 19, height: 18), "识别框翻转并向外扩到选区边界")
        check(doc.undo() && doc.isEmpty && !doc.canUndo && doc.redo() && doc.objects.count == 2, "一键隐码整批只占一步撤销")
    }

    for scale: CGFloat in [1, 2] {
        let side = Int(64 * scale)
        let pixels = CGRect(x: 0, y: 0, width: side, height: side)
        func source(_ level: CGFloat, entire: Bool = false, space: CGColorSpace = ColorSpaces.sRGB) -> PixelSampler {
            let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(gray: 0.5, alpha: 1)
            ctx.fill(pixels)
            ctx.setFillColor(gray: level, alpha: 1)
            ctx.fill(entire ? pixels : CGRect(x: rect.minX * scale, y: (64 - rect.maxY) * scale,
                                               width: rect.width * scale, height: rect.height * scale))
            return PixelSampler(cgImage: ctx.makeImage()!)
        }
        let a = source(0), b = source(1)
        func export(_ sampler: PixelSampler, _ items: [Annotation], crop: CGRect = area,
                    radius: CGFloat = 0, watermark: Bool = false) -> CGImage {
            AnnotationRenderer.bakeExportImage(sampler: sampler, selection: crop, imageScale: scale, annotations: items,
                cornerRadiusPt: radius, watermarkText: "X", watermarkStyle: watermark ? .tiled : .none)!
        }
        func samePixels(_ a: CGImage, _ b: CGImage) -> Bool {
            guard a.width == b.width, a.height == b.height else { return false }
            func bytes(_ image: CGImage) -> Data {
                var data = Data(count: image.width * image.height * 4)
                data.withUnsafeMutableBytes { bytes in
                    let ctx = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                        bitsPerComponent: 8, bytesPerRow: image.width * 4, space: ColorSpaces.sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.setBlendMode(.copy)
                    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                }
                return data
            }
            return bytes(a) == bytes(b)
        }
        let cover = Annotation(payload: .solidRedaction(area), style: style)
        check(samePixels(export(source(0, entire: true), [cover], radius: 13, watermark: true),
                         export(source(1, entire: true), [cover], radius: 13, watermark: true)),
              "圆角边缘和水印明暗不能透出原图差别")
        let fractional = CGRect(x: 20.2, y: 16.2, width: 23.6, height: 27.6)
        let partial = Annotation(payload: .solidRedaction(fractional), style: style)
        let crop = CGRect(x: 3.3, y: 6.2, width: 55, height: 52)
        let result = export(a, [partial], crop: crop)
        let output = PixelSampler(cgImage: result)
        var exact = true
        for y in 0..<result.height {
            for x in 0..<result.width {
                let sx = Int(round(crop.minX * scale)) + x, sy = Int(round(crop.minY * scale)) + y
                let inside = rect.contains(CGPoint(x: CGFloat(sx) / scale, y: CGFloat(sy) / scale))
                let expected = inside ? (32, 93, 141) : a.sampleRGB(px: sx, py: sy)
                if output.sampleRGB(px: x, py: y) != expected { exact = false }
            }
        }
        check(exact, "非整数选区按物理像素向外遮满，框外一像素也不多盖")
        check(samePixels(result, export(b, [partial], crop: crop)), "透明输入色也必须完全遮挡")
        let filterArea = area.insetBy(dx: 5, dy: 5)
        let mark = AnnotationPayload.highlighter(points: [CGPoint(x: 0, y: 30), CGPoint(x: 31, y: 30), CGPoint(x: 64, y: 30)])
        for filter in [AnnotationPayload.mosaic(filterArea), .gaussianBlur(filterArea), mark] {
            let effect = Annotation(payload: filter, style: style)
            _ = export(a, [effect])
            _ = export(b, [effect]) // 预热无遮挡的毛玻璃缓存
            let first = export(a, [effect, mask]), last = export(b, [mask, effect])
            check(samePixels(first, last), "叠加滤镜、调换顺序和缓存命中均不能把敏感像素扩散到框外")
            check(PixelSampler(cgImage: first).sampleRGB(px: side / 2, py: side / 2) == (32, 93, 141),
                  "滤镜不能覆盖纯色遮挡")
            let white = AnnotationStyle(redactionColor: RGBAColor(255, 255, 255))
            let overlap = Annotation(payload: .solidRedaction(CGRect(x: 25, y: 24, width: 12, height: 12)), style: white)
            let top = Annotation(payload: .solidRedaction(CGRect(x: 0, y: 0, width: 64, height: 9)), style: white)
            let group = [mask, overlap, top, effect]
            let covered = export(a, group)
            check(samePixels(covered, export(b, group)), "多框逐行筛选后，遮挡内的原始像素仍不能影响输出")
            check(PixelSampler(cgImage: covered).sampleRGB(px: side / 2, py: side / 2) == (255, 255, 255),
                  "遮挡重叠区域应保留最后的颜色")
            check(samePixels(first, export(a, [effect, mask])), "增删重叠遮挡后不能复用旧的滤镜缓存")
        }
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            let wide = source(1, space: p3)
            let mosaic = Annotation(payload: .mosaic(filterArea), style: style)
            let p3Image = export(wide, [mask, mosaic])
            let p3Mask = PixelSampler(cgImage: p3Image).sampleSRGB(px: side / 2, py: side / 2)
            check(abs(Int(p3Mask.r) - 32) <= 2 && abs(Int(p3Mask.g) - 93) <= 2 && abs(Int(p3Mask.b) - 141) <= 2,
                  "广色域底图上的遮挡色应与输入的 sRGB 色值一致")
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.clearContents(); board.releaseGlobally() }
        check(ClipboardImagePromise.write(cgImage: result, scaleFactor: scale, to: board) >= 0, "写入独立剪贴板")
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let decoded = board.data(forType: type).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
            check(decoded.map { CGImageSourceGetCount($0) } == 1, "剪贴板仅包含一张合成图")
            let image = decoded.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            check(image.map { samePixels(result, $0) } == true, "剪贴板 PNG 和 TIFF 均保留纯色覆盖")
        }
        AnnotationRenderer.purgeCaches()
    }
}
