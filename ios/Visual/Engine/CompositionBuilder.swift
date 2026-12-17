import AVFoundation
import CoreImage

struct BuiltComposition {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix?
    let duration: Double
}

/// Собирает из проекта то, что умеют играть AVPlayer и AVAssetExportSession.
enum CompositionBuilder {
    private static func cm(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90000) }

    private static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        let a = Int(t.a.rounded()), b = Int(t.b.rounded()), c = Int(t.c.rounded()), d = Int(t.d.rounded())
        switch (a, b, c, d) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        default: return .up
        }
    }

    /// Раскладывает клипы по дорожкам так, чтобы на одной дорожке они не пересекались.
    private static func lanes(_ clips: [Clip]) -> [[Clip]] {
        var result: [[Clip]] = []
        for c in clips.sorted(by: { $0.start < $1.start }) {
            var placed = false
            for i in result.indices {
                if let last = result[i].last, last.end <= c.start + 0.001 {
                    result[i].append(c)
                    placed = true
                    break
                }
            }
            if !placed { result.append([c]) }
        }
        return result
    }

    private struct AudioEntry {
        var clip: Clip
        var range: CMTimeRange
    }

    static func build(project source: Project, renderScale: CGFloat = 1, frameRate: Int? = nil) async throws -> BuiltComposition? {
        var project = source
        project.normalize()
        guard !project.main.isEmpty else { return nil }

        let comp = AVMutableComposition()
        var assets: [UUID: AVURLAsset] = [:]
        func asset(for item: MediaItem) -> AVURLAsset {
            if let a = assets[item.id] { return a }
            let a = AVURLAsset(url: Storage.url(item.fileName),
                               options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            assets[item.id] = a
            return a
        }

        var audioTracks: [(track: AVMutableCompositionTrack, entries: [AudioEntry])] = []

        // ---- основная дорожка ----
        guard let mainV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.exportFailed
        }
        let mainA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var mainEntries: [AudioEntry] = []
        var mainLayers: [(layer: VisualInstruction.Layer, range: CMTimeRange)] = []
        var cursor = CMTime.zero

        for clip in project.main {
            guard let item = project.item(clip.mediaID) else { continue }
            let a = asset(for: item)
            guard let vt = try await a.loadTracks(withMediaType: .video).first else { continue }
            let avail = try await vt.load(.timeRange)
            let src = CMTimeRange(start: cm(clip.sourceStart), duration: cm(clip.sourceDuration)).intersection(avail)
            if src.isEmpty { continue }

            try mainV.insertTimeRange(src, of: vt, at: cursor)
            let outDur = CMTimeMultiplyByFloat64(src.duration, multiplier: 1 / clip.speed)
            if clip.speed != 1 {
                mainV.scaleTimeRange(CMTimeRange(start: cursor, duration: src.duration), toDuration: outDur)
            }
            if item.hasAudio, let mainA, let at = try await a.loadTracks(withMediaType: .audio).first {
                let aAvail = try await at.load(.timeRange)
                let aSrc = src.intersection(aAvail)
                if !aSrc.isEmpty {
                    let aOffset = CMTimeMultiplyByFloat64(CMTimeSubtract(aSrc.start, src.start), multiplier: 1 / clip.speed)
                    let aStart = CMTimeAdd(cursor, aOffset)
                    try mainA.insertTimeRange(aSrc, of: at, at: aStart)
                    if clip.speed != 1 {
                        mainA.scaleTimeRange(CMTimeRange(start: aStart, duration: aSrc.duration),
                                             toDuration: CMTimeMultiplyByFloat64(aSrc.duration, multiplier: 1 / clip.speed))
                    }
                    mainEntries.append(AudioEntry(clip: clip, range: CMTimeRange(start: cursor, duration: outDur)))
                }
            }
            let tf = try await vt.load(.preferredTransform)
            let range = CMTimeRange(start: cursor, duration: outDur)
            let layer = VisualInstruction.Layer(trackID: mainV.trackID, orientation: orientation(for: tf),
                                                start: cursor.seconds, duration: outDur.seconds, clip: clip)
            mainLayers.append((layer, range))
            cursor = CMTimeAdd(cursor, outDur)
        }
        guard !mainLayers.isEmpty else { throw MediaError.exportFailed }
        if let mainA {
            if mainEntries.isEmpty { comp.removeTrack(mainA) } else { audioTracks.append((mainA, mainEntries)) }
        }

        let total = cursor
        let totalSec = total.seconds

        func clamp(_ c: Clip) -> Clip? {
            guard c.start < totalSec - 0.05 else { return nil }
            var c = c
            if c.end > totalSec { c.sourceDuration = (totalSec - c.start) * c.speed }
            return c
        }

        // ---- накладки ----
        var overlayLayers: [(layer: VisualInstruction.Layer, range: CMTimeRange)] = []
        for lane in lanes(project.overlays.compactMap(clamp)) {
            guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let au = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            var entries: [AudioEntry] = []
            for clip in lane {
                guard let item = project.item(clip.mediaID) else { continue }
                let a = asset(for: item)
                guard let vt = try await a.loadTracks(withMediaType: .video).first else { continue }
                let avail = try await vt.load(.timeRange)
                let src = CMTimeRange(start: cm(clip.sourceStart), duration: cm(clip.sourceDuration)).intersection(avail)
                if src.isEmpty { continue }
                let at = cm(clip.start)
                try v.insertTimeRange(src, of: vt, at: at)
                let outDur = CMTimeMultiplyByFloat64(src.duration, multiplier: 1 / clip.speed)
                if clip.speed != 1 {
                    v.scaleTimeRange(CMTimeRange(start: at, duration: src.duration), toDuration: outDur)
                }
                if item.hasAudio, let au, let atr = try await a.loadTracks(withMediaType: .audio).first {
                    let aAvail = try await atr.load(.timeRange)
                    let aSrc = src.intersection(aAvail)
                    if !aSrc.isEmpty {
                        let aOffset = CMTimeMultiplyByFloat64(CMTimeSubtract(aSrc.start, src.start), multiplier: 1 / clip.speed)
                        let aStart = CMTimeAdd(at, aOffset)
                        try au.insertTimeRange(aSrc, of: atr, at: aStart)
                        if clip.speed != 1 {
                            au.scaleTimeRange(CMTimeRange(start: aStart, duration: aSrc.duration),
                                              toDuration: CMTimeMultiplyByFloat64(aSrc.duration, multiplier: 1 / clip.speed))
                        }
                        entries.append(AudioEntry(clip: clip, range: CMTimeRange(start: at, duration: outDur)))
                    }
                }
                let tf = try await vt.load(.preferredTransform)
                let layer = VisualInstruction.Layer(trackID: v.trackID, orientation: orientation(for: tf),
                                                    start: at.seconds, duration: outDur.seconds, clip: clip)
                overlayLayers.append((layer, CMTimeRange(start: at, duration: outDur)))
            }
            if let au {
                if entries.isEmpty { comp.removeTrack(au) } else { audioTracks.append((au, entries)) }
            }
        }

        // ---- музыка и звуки ----
        for lane in lanes(project.audios.compactMap(clamp)) {
            guard let au = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var entries: [AudioEntry] = []
            for clip in lane {
                guard let item = project.item(clip.mediaID) else { continue }
                let a = asset(for: item)
                guard let atr = try await a.loadTracks(withMediaType: .audio).first else { continue }
                let avail = try await atr.load(.timeRange)
                let src = CMTimeRange(start: cm(clip.sourceStart), duration: cm(clip.sourceDuration)).intersection(avail)
                if src.isEmpty { continue }
                let at = cm(clip.start)
                try au.insertTimeRange(src, of: atr, at: at)
                let outDur = CMTimeMultiplyByFloat64(src.duration, multiplier: 1 / clip.speed)
                if clip.speed != 1 {
                    au.scaleTimeRange(CMTimeRange(start: at, duration: src.duration), toDuration: outDur)
                }
                entries.append(AudioEntry(clip: clip, range: CMTimeRange(start: at, duration: outDur)))
            }
            if entries.isEmpty { comp.removeTrack(au) } else { audioTracks.append((au, entries)) }
        }

        // ---- громкость и плавность звука ----
        var params: [AVMutableAudioMixInputParameters] = []
        for (track, entries) in audioTracks {
            let p = AVMutableAudioMixInputParameters(track: track)
            for e in entries.sorted(by: { $0.range.start < $1.range.start }) {
                let v = Float(e.clip.volume)
                let len = e.range.duration.seconds
                let fi = min(e.clip.fadeIn, len / 2)
                let fo = min(e.clip.fadeOut, len / 2)
                p.setVolume(fi > 0 ? 0 : v, at: e.range.start)
                if fi > 0 {
                    p.setVolumeRamp(fromStartVolume: 0, toEndVolume: v,
                                    timeRange: CMTimeRange(start: e.range.start, duration: cm(fi)))
                }
                if fo > 0 {
                    p.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                    timeRange: CMTimeRange(start: CMTimeSubtract(e.range.end, cm(fo)), duration: cm(fo)))
                }
            }
            params.append(p)
        }
        var audioMix: AVMutableAudioMix?
        if !params.isEmpty {
            let m = AVMutableAudioMix()
            m.inputParameters = params
            audioMix = m
        }

        // ---- отрезки для композитора ----
        var cuts: [CMTime] = []
        for s in mainLayers + overlayLayers {
            cuts.append(s.range.start)
            cuts.append(s.range.end)
        }
        cuts = cuts.filter { $0 > .zero && $0 < total }.sorted()
        var bounds: [CMTime] = [.zero]
        for c in cuts where CMTimeSubtract(c, bounds[bounds.count - 1]).seconds > 0.001 && CMTimeSubtract(total, c).seconds > 0.001 {
            bounds.append(c)
        }
        bounds.append(total)

        let texts = project.texts.filter { $0.start < totalSec }
        var instructions: [VisualInstruction] = []
        for i in 0..<(bounds.count - 1) {
            let b0 = bounds[i], b1 = bounds[i + 1]
            let mid = CMTimeAdd(b0, CMTimeMultiplyByFloat64(CMTimeSubtract(b1, b0), multiplier: 0.5))
            var layers: [VisualInstruction.Layer] = []
            for s in mainLayers where s.range.containsTime(mid) { layers.append(s.layer) }
            for s in overlayLayers where s.range.containsTime(mid) { layers.append(s.layer) }
            instructions.append(VisualInstruction(timeRange: CMTimeRange(start: b0, end: b1), layers: layers, texts: texts))
        }

        let size = project.aspect.size
        let vc = AVMutableVideoComposition()
        vc.customVideoCompositorClass = VisualCompositor.self
        // Один и тот же явный FPS проходит от настроек до композитора и кодировщика.
        let fps = ExportSettings.validFrameRate(frameRate ?? ExportSettings.recommendedFPS(for: project))
        vc.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        vc.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        vc.renderSize = CGSize(width: (size.width * renderScale / 2).rounded() * 2,
                               height: (size.height * renderScale / 2).rounded() * 2)
        vc.instructions = instructions

        return BuiltComposition(composition: comp, videoComposition: vc, audioMix: audioMix, duration: totalSec)
    }
}
