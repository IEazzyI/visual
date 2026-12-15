import AVFoundation
import CoreImage
import Vision

/// Досоздание кадров: между каждой парой соседних кадров рисует промежуточные
/// по оптическому потоку (Vision), чтобы видео стало плавнее, а замедление не дёргалось.
enum FrameGenerator {
    struct Output {
        let duration: Double
        let fps: Double
        let usedFlow: Bool      // false — оптический поток недоступен, кадры смешивались
        let hasAudio: Bool
        let flowError: String?  // почему поток не сработал (если не сработал)
    }

    typealias Frame = (pb: CVPixelBuffer, pts: CMTime)

    private final class State {
        var prev: Frame?
        var pending: [Frame] = []
        var sign: Float?
        var usedFlow = false
        var flowFailed = false
        var flowError: String?
        var cancelled = false
        var failed: Error?
    }

    private static func cm(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90000) }

    static func generate(source: URL, start: Double, duration: Double, factor: Int, hasAudio: Bool,
                         output: URL, progress: @escaping (Double) -> Void) async throws -> Output {
        let factor = max(2, min(factor, 8))
        let asset = AVURLAsset(url: source)
        guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError.unreadable }
        let natural = try await vt.load(.naturalSize)
        let transform = try await vt.load(.preferredTransform)
        let nominal = try await vt.load(.nominalFrameRate)

        // рабочий размер: не больше 1280 px по длинной стороне
        let k = min(1, 1280 / max(natural.width, natural.height))
        let ww = max(2, Int((natural.width * k / 2).rounded()) * 2)
        let hh = max(2, Int((natural.height * k / 2).rounded()) * 2)
        let outFps = Double(nominal > 0 ? nominal : 30) * Double(factor)

        let range = CMTimeRange(start: cm(start), duration: cm(duration))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let vOut = AVAssetReaderTrackOutput(track: vt, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ])
        guard reader.canAdd(vOut) else { throw MediaError.unreadable }
        reader.add(vOut)

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: ww,
            AVVideoHeightKey: hh,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Int(Double(ww * hh) * outFps * 0.1)],
        ])
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: ww,
                kCVPixelBufferHeightKey as String: hh,
            ])
        guard writer.canAdd(vIn) else { throw MediaError.unreadable }
        writer.add(vIn)

        // звук копируется как есть
        var aIn: AVAssetWriterInput?
        var aOut: AVAssetReaderTrackOutput?
        if hasAudio, let at = try await asset.loadTracks(withMediaType: .audio).first,
           let fmt = try await at.load(.formatDescriptions).first {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
            i.expectsMediaDataInRealTime = false
            let o = AVAssetReaderTrackOutput(track: at, outputSettings: nil)
            if writer.canAdd(i), reader.canAdd(o) {
                writer.add(i)
                reader.add(o)
                aIn = i
                aOut = o
            }
        }

        guard reader.startReading() else { throw reader.error ?? MediaError.unreadable }
        guard writer.startWriting() else { throw writer.error ?? MediaError.unreadable }
        writer.startSession(atSourceTime: range.start)

        let state = State()
        let ctx = CIContext(options: nil)
        let group = DispatchGroup()
        let vq = DispatchQueue(label: "app.visual.framegen.video")
        let aq = DispatchQueue(label: "app.visual.framegen.audio")

        group.enter()
        vIn.requestMediaDataWhenReady(on: vq) {
            while vIn.isReadyForMoreMediaData {
                if state.cancelled || state.failed != nil {
                    vIn.markAsFinished()
                    group.leave()
                    return
                }
                if !state.pending.isEmpty {
                    let f = state.pending.removeFirst()
                    if !adaptor.append(f.pb, withPresentationTime: f.pts) {
                        state.failed = writer.error ?? MediaError.exportFailed
                    }
                    continue
                }
                guard let sb = vOut.copyNextSampleBuffer() else {
                    if let p = state.prev {
                        state.pending.append(p)
                        state.prev = nil
                        continue
                    }
                    vIn.markAsFinished()
                    group.leave()
                    return
                }
                guard let src = CMSampleBufferGetImageBuffer(sb),
                      let scaled = scaledBuffer(src, ctx: ctx, w: ww, h: hh) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                let cur: Frame = (scaled, pts)
                if let p = state.prev {
                    state.pending.append(p)
                    state.pending.append(contentsOf: inbetweens(from: p, to: cur, factor: factor, state: state, w: ww, h: hh))
                }
                state.prev = cur
                progress(min(1, max(0, (pts - range.start).seconds / max(duration, 0.001))))
            }
        }

        if let aIn = aIn, let aOut = aOut {
            group.enter()
            aIn.requestMediaDataWhenReady(on: aq) {
                while aIn.isReadyForMoreMediaData {
                    if state.cancelled || state.failed != nil {
                        aIn.markAsFinished()
                        group.leave()
                        return
                    }
                    if let sb = aOut.copyNextSampleBuffer() {
                        aIn.append(sb)
                    } else {
                        aIn.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                group.notify(queue: .global()) { c.resume() }
            }
        } onCancel: {
            state.cancelled = true
        }

        if state.cancelled || Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw CancellationError()
        }
        if let e = state.failed {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw e
        }
        await writer.finishWriting()
        if writer.status != .completed {
            try? FileManager.default.removeItem(at: output)
            throw writer.error ?? MediaError.exportFailed
        }
        progress(1)
        return Output(duration: duration, fps: outFps, usedFlow: state.usedFlow, hasAudio: aIn != nil,
                      flowError: state.flowError)
    }

    // MARK: - кадры

    private static func newBuffer(w: Int, h: Int) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &out)
        return out
    }

    private static func scaledBuffer(_ src: CVPixelBuffer, ctx: CIContext, w: Int, h: Int) -> CVPixelBuffer? {
        guard let out = newBuffer(w: w, h: h) else { return nil }
        let img = CIImage(cvPixelBuffer: src)
        let sx = CGFloat(w) / img.extent.width
        let sy = CGFloat(h) / img.extent.height
        ctx.render(img.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: out)
        return out
    }

    private static func opticalFlow(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> CVPixelBuffer {
        let req = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: b, options: [:])
        req.computationAccuracy = .medium
        req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        let handler = VNImageRequestHandler(cvPixelBuffer: a, options: [:])
        try handler.perform([req])
        guard let obs = req.results?.first as? VNPixelBufferObservation else { throw MediaError.unreadable }
        return obs.pixelBuffer
    }

    private static func inbetweens(from a: Frame, to b: Frame, factor: Int, state: State, w: Int, h: Int) -> [Frame] {
        var flow: CVPixelBuffer?
        if !state.flowFailed {
            do {
                flow = try opticalFlow(a.pb, b.pb)
            } catch {
                let ns = error as NSError
                state.flowError = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
                state.flowFailed = true
            }
        }
        var cut = false
        var sign: Float = state.sign ?? 1
        if let f = flow {
            let c = analyze(a: a.pb, b: b.pb, flow: f)
            cut = c.sceneCut
            if state.sign == nil, let s = c.bestSign {
                state.sign = s
                sign = s
            }
            if !cut { state.usedFlow = true }
        } else {
            cut = analyze(a: a.pb, b: b.pb, flow: nil).sceneCut
        }

        var result: [Frame] = []
        let dt = CMTimeSubtract(b.pts, a.pts)
        for i in 1..<factor {
            let t = Float(i) / Float(factor)
            guard let out = newBuffer(w: w, h: h) else { continue }
            synthesize(a: a.pb, b: b.pb, flow: cut ? nil : flow, hold: cut, t: t, sign: sign, out: out)
            result.append((out, CMTimeAdd(a.pts, CMTimeMultiplyByFloat64(dt, multiplier: Double(t)))))
        }
        return result
    }

    // MARK: - пиксели

    @inline(__always)
    private static func bilinear(_ p: UnsafePointer<UInt8>, _ bpr: Int, _ w: Int, _ h: Int,
                                 _ x: Float, _ y: Float) -> (Float, Float, Float) {
        let xc = min(max(x, 0), Float(w - 1))
        let yc = min(max(y, 0), Float(h - 1))
        let x0 = Int(xc), y0 = Int(yc)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let fx = xc - Float(x0), fy = yc - Float(y0)
        let r0 = p + y0 * bpr, r1 = p + y1 * bpr
        @inline(__always) func ch(_ c: Int) -> Float {
            let top = Float(r0[x0 * 4 + c]) * (1 - fx) + Float(r0[x1 * 4 + c]) * fx
            let bot = Float(r1[x0 * 4 + c]) * (1 - fx) + Float(r1[x1 * 4 + c]) * fx
            return top * (1 - fy) + bot * fy
        }
        return (ch(0), ch(1), ch(2))
    }

    /// Средний сдвиг, подбор знака потока и определение смены плана.
    /// Поток u(x) должен давать B(x) ≈ A(x + u(x)); у Vision знак/сетка могут отличаться — проверяем по ошибке.
    private static func analyze(a: CVPixelBuffer, b: CVPixelBuffer, flow: CVPixelBuffer?) -> (bestSign: Float?, sceneCut: Bool) {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return (nil, false) }
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        let ba = CVPixelBufferGetBytesPerRow(a), bb = CVPixelBufferGetBytesPerRow(b)
        let A = UnsafePointer(pa.assumingMemoryBound(to: UInt8.self))
        let B = UnsafePointer(pb.assumingMemoryBound(to: UInt8.self))

        var fPtr: UnsafePointer<Float>?
        var fw = 1, fh = 1, fstride = 1
        if let f = flow {
            CVPixelBufferLockBaseAddress(f, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(f) {
                fPtr = UnsafePointer(base.assumingMemoryBound(to: Float.self))
                fw = CVPixelBufferGetWidth(f)
                fh = CVPixelBufferGetHeight(f)
                fstride = CVPixelBufferGetBytesPerRow(f) / 4
            }
        }
        defer { if let f = flow { CVPixelBufferUnlockBaseAddress(f, .readOnly) } }

        var diff: Float = 0, errPlus: Float = 0, errMinus: Float = 0, mag: Float = 0
        var n: Float = 0
        let sxk = Float(w) / Float(fw), syk = Float(h) / Float(fh)
        var y = 2
        while y < h - 2 {
            var x = 2
            while x < w - 2 {
                let bp = B + y * bb + x * 4
                let ap = A + y * ba + x * 4
                diff += (abs(Float(bp[0]) - Float(ap[0])) + abs(Float(bp[1]) - Float(ap[1])) + abs(Float(bp[2]) - Float(ap[2]))) / 3
                if let F = fPtr {
                    let fx = min(fw - 1, x * fw / w), fy = min(fh - 1, y * fh / h)
                    let p = F + fy * fstride + fx * 2
                    let ux = p[0] * sxk, uy = p[1] * syk
                    mag += abs(ux) + abs(uy)
                    let m = bilinear(A, ba, w, h, Float(x) + ux, Float(y) + uy)
                    let q = bilinear(A, ba, w, h, Float(x) - ux, Float(y) - uy)
                    errPlus += (abs(m.0 - Float(bp[0])) + abs(m.1 - Float(bp[1])) + abs(m.2 - Float(bp[2]))) / 3
                    errMinus += (abs(q.0 - Float(bp[0])) + abs(q.1 - Float(bp[1])) + abs(q.2 - Float(bp[2]))) / 3
                }
                n += 1
                x += 4
            }
            y += 4
        }
        guard n > 0 else { return (nil, false) }
        let cut = diff / n > 38
        var best: Float?
        if fPtr != nil, mag / n > 0.3, abs(errPlus - errMinus) / n > 0.05 {
            best = errPlus <= errMinus ? 1 : -1
        }
        return (best, cut)
    }

    private static func synthesize(a: CVPixelBuffer, b: CVPixelBuffer, flow: CVPixelBuffer?, hold: Bool,
                                   t: Float, sign: Float, out: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        var flowLocked = false
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
            CVPixelBufferUnlockBaseAddress(out, [])
            if flowLocked, let f = flow { CVPixelBufferUnlockBaseAddress(f, .readOnly) }
        }
        guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b),
              let po = CVPixelBufferGetBaseAddress(out) else { return }
        let w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out)
        let ba = CVPixelBufferGetBytesPerRow(a), bb = CVPixelBufferGetBytesPerRow(b), bo = CVPixelBufferGetBytesPerRow(out)
        let A = UnsafePointer(pa.assumingMemoryBound(to: UInt8.self))
        let B = UnsafePointer(pb.assumingMemoryBound(to: UInt8.self))
        let O = po.assumingMemoryBound(to: UInt8.self)

        // смена плана: просто удерживаем кадр A
        if hold {
            for y in 0..<h {
                memcpy(O + y * bo, A + y * ba, w * 4)
            }
            return
        }

        var F: UnsafePointer<Float>?
        var fw = 1, fh = 1, fstride = 1
        if let f = flow {
            CVPixelBufferLockBaseAddress(f, .readOnly)
            flowLocked = true
            if let base = CVPixelBufferGetBaseAddress(f) {
                F = UnsafePointer(base.assumingMemoryBound(to: Float.self))
                fw = CVPixelBufferGetWidth(f)
                fh = CVPixelBufferGetHeight(f)
                fstride = CVPixelBufferGetBytesPerRow(f) / 4
            }
        }
        let sxk = Float(w) / Float(fw), syk = Float(h) / Float(fh)
        let ta = t, tb = 1 - t

        for y in 0..<h {
            let orow = O + y * bo
            for x in 0..<w {
                var ux: Float = 0, uy: Float = 0
                if let F = F {
                    let fx = min(fw - 1, x * fw / w), fy = min(fh - 1, y * fh / h)
                    let p = F + fy * fstride + fx * 2
                    ux = p[0] * sxk * sign
                    uy = p[1] * syk * sign
                }
                // I_t(x) = (1-t)·A(x + t·u) + t·B(x - (1-t)·u)
                let ca = bilinear(A, ba, w, h, Float(x) + ta * ux, Float(y) + ta * uy)
                let cb = bilinear(B, bb, w, h, Float(x) - tb * ux, Float(y) - tb * uy)
                let o = orow + x * 4
                o[0] = UInt8(min(255, max(0, ca.0 * tb + cb.0 * ta)))
                o[1] = UInt8(min(255, max(0, ca.1 * tb + cb.1 * ta)))
                o[2] = UInt8(min(255, max(0, ca.2 * tb + cb.2 * ta)))
                o[3] = 255
            }
        }
    }
}
