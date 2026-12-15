import AVFoundation
import CoreImage
import UIKit

/// Инструкция на один отрезок монтажа: какие видеодорожки видны и какие тексты лежат поверх.
final class VisualInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    struct Layer {
        var trackID: CMPersistentTrackID
        var orientation: CGImagePropertyOrientation
        var start: Double       // начало клипа на таймлайне, сек
        var duration: Double
        var clip: Clip
    }

    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let layers: [Layer]
    let texts: [TextItem]

    init(timeRange: CMTimeRange, layers: [Layer], texts: [TextItem]) {
        self.timeRange = timeRange
        self.layers = layers
        self.texts = texts
        var ids: [NSValue] = []
        for l in layers {
            let v = NSNumber(value: l.trackID) as NSValue
            if !ids.contains(v) { ids.append(v) }
        }
        self.requiredSourceTrackIDs = ids
        super.init()
    }
}

final class VisualCompositor: NSObject, AVVideoCompositing {
    private let queue = DispatchQueue(label: "app.visual.compositor")
    private let ciContext = CIContext(options: nil)
    private var textCache: [String: CIImage] = [:]

    var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: Any] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func cancelAllPendingVideoCompositionRequests() {}

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        let request = asyncVideoCompositionRequest
        queue.async { [self] in
            guard let instruction = request.videoCompositionInstruction as? VisualInstruction,
                  let outBuffer = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "Visual", code: -1))
                return
            }
            let size = request.renderContext.size
            let rect = CGRect(origin: .zero, size: size)
            let t = CMTimeGetSeconds(request.compositionTime)

            var result = CIImage(color: CIColor.black).cropped(to: rect)
            for layer in instruction.layers {
                guard let pb = request.sourceFrame(byTrackID: layer.trackID) else { continue }
                let placed = place(CIImage(cvPixelBuffer: pb), layer: layer, size: size, t: t)
                result = placed.composited(over: result)
            }
            for text in instruction.texts where t >= text.start && t < text.end {
                if let img = composeText(text, size: size, t: t) {
                    result = img.composited(over: result)
                }
            }
            result = result.cropped(to: rect)
            ciContext.render(result, to: outBuffer, bounds: rect, colorSpace: CGColorSpaceCreateDeviceRGB())
            request.finish(withComposedVideoFrame: outBuffer)
        }
    }

    // MARK: - видео и картинки

    private func fade(start: Double, duration: Double, fadeIn: Double, fadeOut: Double, t: Double) -> Double {
        let lt = t - start
        var f = 1.0
        if fadeIn > 0 { f = min(f, lt / fadeIn) }
        if fadeOut > 0 { f = min(f, (duration - lt) / fadeOut) }
        return min(1, max(0, f))
    }

    private func place(_ source: CIImage, layer: VisualInstruction.Layer, size: CGSize, t: Double) -> CIImage {
        let c = layer.clip
        var img = source.oriented(layer.orientation)
        let e = img.extent
        img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        img = applyColor(img, clip: c)

        let w = img.extent.width, h = img.extent.height
        guard w > 0, h > 0 else { return img }
        let fit = min(size.width / w, size.height / h) * CGFloat(c.scale)
        let cx = CGFloat(c.posX) * size.width
        let cy = (1 - CGFloat(c.posY)) * size.height
        let tf = CGAffineTransform(translationX: -w / 2, y: -h / 2)
            .concatenating(CGAffineTransform(scaleX: fit, y: fit))
            .concatenating(CGAffineTransform(rotationAngle: -CGFloat(c.rotation) * .pi / 180))
            .concatenating(CGAffineTransform(translationX: cx, y: cy))
        img = img.transformed(by: tf)

        let alpha = c.opacity * fade(start: layer.start, duration: layer.duration, fadeIn: c.fadeIn, fadeOut: c.fadeOut, t: t)
        return withAlpha(img, alpha)
    }

    private func withAlpha(_ img: CIImage, _ alpha: Double) -> CIImage {
        if alpha >= 0.999 { return img }
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, alpha))),
        ])
    }

    private func applyColor(_ input: CIImage, clip c: Clip) -> CIImage {
        var img = input
        switch c.filter {
        case .none:
            break
        case .vivid:
            img = img.applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.4, "inputContrast": 1.1])
        case .warm:
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1.08, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1.0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.9, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        case .cool:
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.92, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1.0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1.1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        case .bw:
            img = img.applyingFilter("CIPhotoEffectMono")
        case .vintage:
            img = img.applyingFilter("CISepiaTone", parameters: ["inputIntensity": 0.55])
            img = img.applyingFilter("CIColorControls", parameters: ["inputContrast": 0.92])
        case .drama:
            img = img.applyingFilter("CIColorControls", parameters: [
                "inputContrast": 1.35, "inputBrightness": -0.05, "inputSaturation": 1.1,
            ])
        }
        if c.brightness != 0 || c.contrast != 1 || c.saturation != 1 {
            img = img.applyingFilter("CIColorControls", parameters: [
                "inputBrightness": c.brightness,
                "inputContrast": c.contrast,
                "inputSaturation": c.saturation,
            ])
        }
        return img
    }

    // MARK: - текст

    private func composeText(_ item: TextItem, size: CGSize, t: Double) -> CIImage? {
        guard !item.text.isEmpty, var img = textImage(item, size: size) else { return nil }
        let lt = t - item.start
        let p = min(1, max(0, lt / 0.4))
        var alpha = fade(start: item.start, duration: item.duration, fadeIn: 0, fadeOut: 0.2, t: t)
        let cx = CGFloat(item.posX) * size.width
        let cy = (1 - CGFloat(item.posY)) * size.height

        switch item.anim {
        case .none:
            break
        case .fade:
            alpha *= p
        case .pop:
            let s = CGFloat(0.6 + 0.4 * (1 - pow(1 - p, 3)))
            alpha *= p
            img = img.transformed(by: CGAffineTransform(translationX: -cx, y: -cy)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: cx, y: cy)))
        case .slide:
            alpha *= p
            img = img.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(1 - p) * size.height * 0.06))
        }
        return withAlpha(img, alpha)
    }

    private func textImage(_ item: TextItem, size: CGSize) -> CIImage? {
        let key = "\(item.id)|\(item.text)|\(item.size)|\(item.colorHex)|\(item.posX)|\(item.posY)|\(item.bold)|\(item.outline)|\(item.box)|\(item.shadow)|\(Int(size.width))x\(Int(size.height))"
        if let cached = textCache[key] { return cached }
        if textCache.count > 48 { textCache.removeAll() }

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let ui = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            let fontSize = CGFloat(item.size) * size.height
            let font = UIFont.systemFont(ofSize: fontSize, weight: item.bold ? .bold : .medium)
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor(hex: item.colorHex),
                .paragraphStyle: para,
            ]
            if item.shadow {
                let sh = NSShadow()
                sh.shadowColor = UIColor.black.withAlphaComponent(0.7)
                sh.shadowBlurRadius = fontSize * 0.15
                sh.shadowOffset = CGSize(width: 0, height: fontSize * 0.05)
                attrs[.shadow] = sh
            }
            let opts: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            let str = NSAttributedString(string: item.text, attributes: attrs)
            let b = str.boundingRect(with: CGSize(width: size.width * 0.9, height: .greatestFiniteMagnitude), options: opts, context: nil)
            let rw = ceil(b.width), rh = ceil(b.height)
            let r = CGRect(x: CGFloat(item.posX) * size.width - rw / 2,
                           y: CGFloat(item.posY) * size.height - rh / 2,
                           width: rw, height: rh)
            if item.box {
                UIColor.black.withAlphaComponent(0.55).setFill()
                UIBezierPath(roundedRect: r.insetBy(dx: -fontSize * 0.3, dy: -fontSize * 0.15), cornerRadius: fontSize * 0.25).fill()
            }
            if item.outline {
                var oa = attrs
                oa[.strokeColor] = UIColor.black
                oa[.strokeWidth] = 10
                oa.removeValue(forKey: .shadow)
                NSAttributedString(string: item.text, attributes: oa).draw(with: r, options: opts, context: nil)
            }
            str.draw(with: r, options: opts, context: nil)
        }
        guard let cg = ui.cgImage else { return nil }
        let img = CIImage(cgImage: cg)
        textCache[key] = img
        return img
    }
}
