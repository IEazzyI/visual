import AVFoundation
import SwiftUI

final class PlayerController: ObservableObject {
    let player = AVPlayer()
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var duration: Double = 0

    private var timeObserver: Any?
    private var buildTask: Task<Void, Never>?
    private var generation = 0

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            guard let self = self, time.seconds.isFinite else { return }
            if self.isPlaying { self.currentTime = time.seconds }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.isPlaying = false
            self.currentTime = self.duration
        }
    }

    deinit {
        if let o = timeObserver { player.removeTimeObserver(o) }
    }

    /// Пересобирает превью из проекта. Текущее время и состояние воспроизведения сохраняются.
    func load(project: Project) {
        generation += 1
        let gen = generation
        let keepTime = currentTime
        let wasPlaying = isPlaying
        buildTask?.cancel()
        buildTask = Task {
            let built = try? await CompositionBuilder.build(project: project)
            if Task.isCancelled { return }
            await MainActor.run {
                guard gen == self.generation else { return }
                self.apply(built, time: keepTime, play: wasPlaying)
            }
        }
    }

    private func apply(_ built: BuiltComposition?, time: Double, play: Bool) {
        guard let built = built else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            duration = 0
            currentTime = 0
            isPlaying = false
            return
        }
        let item = AVPlayerItem(asset: built.composition)
        item.videoComposition = built.videoComposition
        item.audioMix = built.audioMix
        player.replaceCurrentItem(with: item)
        duration = built.duration
        let t = min(time, max(0, duration - 0.05))
        currentTime = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self = self else { return }
            if play { self.player.play() } else { self.isPlaying = false }
        }
        if !play { isPlaying = false }
    }

    func seek(_ seconds: Double) {
        let t = min(max(0, seconds), duration)
        currentTime = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func play() {
        guard player.currentItem != nil else { return }
        if currentTime >= duration - 0.05 { seek(0) }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }
}
