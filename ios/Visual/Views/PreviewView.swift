import SwiftUI
import AVFoundation

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.backgroundColor = .black
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }
}

struct PreviewView: View {
    @EnvironmentObject var store: ProjectStore
    @State private var dragBase: CGPoint?
    @State private var scaleBase: Double?

    var body: some View {
        GeometryReader { geo in
            let box = fitted(in: CGSize(width: geo.size.width - 16, height: geo.size.height - 16),
                             ratio: store.project.aspect.ratio)
            ZStack {
                Color.black
                PlayerView(player: store.player.player)
                if store.project.main.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "film.stack").font(.largeTitle)
                        Text("Добавьте видео или фото").font(.subheadline)
                    }
                    .foregroundColor(Theme.muted)
                }
            }
            .frame(width: box.width, height: box.height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(dragGesture(box: box))
            .simultaneousGesture(pinchGesture)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .frame(maxHeight: .infinity)
    }

    private func fitted(in size: CGSize, ratio: CGFloat) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        if size.width / size.height > ratio {
            return CGSize(width: size.height * ratio, height: size.height)
        }
        return CGSize(width: size.width, height: size.width / ratio)
    }

    private func dragGesture(box: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard let sel = store.selection, box.width > 0, box.height > 0 else { return }
                if dragBase == nil {
                    guard let p = store.position(of: sel) else { return }
                    store.checkpoint()
                    dragBase = p
                }
                if let b = dragBase {
                    store.setPosition(sel,
                                      x: Double(b.x) + Double(v.translation.width / box.width),
                                      y: Double(b.y) + Double(v.translation.height / box.height))
                }
            }
            .onEnded { _ in dragBase = nil }
    }

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { s in
                guard let sel = store.selection else { return }
                switch sel {
                case .clip(let id):
                    guard let c = store.clip(id), c.track != .audio else { return }
                    if scaleBase == nil { store.checkpoint(); scaleBase = c.scale }
                    if let b = scaleBase { store.updateClip(id) { $0.scale = min(5, max(0.1, b * Double(s))) } }
                case .text(let id):
                    guard let t = store.text(id) else { return }
                    if scaleBase == nil { store.checkpoint(); scaleBase = t.size }
                    if let b = scaleBase { store.updateText(id) { $0.size = min(0.4, max(0.02, b * Double(s))) } }
                }
            }
            .onEnded { _ in scaleBase = nil }
    }
}
