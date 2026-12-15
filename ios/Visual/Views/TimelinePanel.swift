import SwiftUI

private let gutter: CGFloat = 12

struct TimelinePanel: View {
    @EnvironmentObject var store: ProjectStore
    let pps: CGFloat

    var body: some View {
        let total = max(store.project.duration, 1)
        let contentW = CGFloat(total) * pps + 180
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        RulerRow(total: total, pps: pps)
                        trackRow(height: 52) {
                            ForEach(store.project.main) { c in
                                ClipBlock(clip: c, pps: pps, height: 52, tint: Theme.mainTrack, movable: false)
                            }
                        }
                        trackRow(height: 34) {
                            ForEach(store.project.overlays) { c in
                                ClipBlock(clip: c, pps: pps, height: 34, tint: Theme.overlayTrack, movable: true)
                            }
                        }
                        trackRow(height: 30) {
                            ForEach(store.project.texts) { t in
                                TextBlock(item: t, pps: pps, height: 30)
                            }
                        }
                        trackRow(height: 34) {
                            ForEach(store.project.audios) { c in
                                ClipBlock(clip: c, pps: pps, height: 34, tint: Theme.audioTrack, movable: true)
                            }
                        }
                    }
                    .padding(.leading, gutter)

                    PlayheadView(player: store.player, pps: pps)
                    ScrollAnchors(count: Int(total / 2) + 2, pps: pps)
                    AutoScroll(player: store.player, proxy: proxy)
                }
                .frame(width: contentW, alignment: .topLeading)
            }
        }
        .padding(.top, 4)
        .background(Theme.panel)
    }

    private func trackRow<Content: View>(height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { store.select(nil) }
            content()
        }
        .frame(height: height, alignment: .topLeading)
    }
}

struct RulerRow: View {
    @EnvironmentObject var store: ProjectStore
    let total: Double
    let pps: CGFloat

    var body: some View {
        let step = pps >= 50 ? 1 : (pps >= 25 ? 2 : 5)
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
            ForEach(Array(stride(from: 0, through: Int(total) + 2, by: step)), id: \.self) { s in
                HStack(spacing: 3) {
                    Rectangle().fill(Theme.line).frame(width: 1, height: 10)
                    Text("\(s / 60):\(String(format: "%02d", s % 60))")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.muted)
                }
                .offset(x: CGFloat(s) * pps)
            }
        }
        .frame(height: 20, alignment: .topLeading)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    store.player.pause()
                    store.player.seek(Double(v.location.x / pps))
                }
        )
    }
}

struct PlayheadView: View {
    @ObservedObject var player: PlayerController
    let pps: CGFloat

    var body: some View {
        Rectangle()
            .fill(Theme.playhead)
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .top) {
                Circle().fill(Theme.playhead).frame(width: 10, height: 10).offset(y: -2)
            }
            .offset(x: gutter + CGFloat(player.currentTime) * pps - 1)
            .allowsHitTesting(false)
    }
}

/// Невидимые якоря через каждые 2 секунды: к ним прокручивается таймлайн во время проигрывания.
struct ScrollAnchors: View {
    let count: Int
    let pps: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<count, id: \.self) { i in
                Color.clear
                    .frame(width: 1, height: 1)
                    .id(i)
                    .offset(x: gutter + CGFloat(i * 2) * pps)
            }
        }
        .allowsHitTesting(false)
    }
}

struct AutoScroll: View {
    @ObservedObject var player: PlayerController
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: Int(player.currentTime / 2)) { k in
                guard player.isPlaying else { return }
                withAnimation(.linear(duration: 0.4)) {
                    proxy.scrollTo(k, anchor: UnitPoint(x: 0.2, y: 0))
                }
            }
    }
}

// MARK: - клипы

struct ClipBlock: View {
    @EnvironmentObject var store: ProjectStore
    let clip: Clip
    let pps: CGFloat
    let height: CGFloat
    let tint: Color
    let movable: Bool
    @State private var moveBase: Double?

    private var isSelected: Bool { store.selection == .clip(clip.id) }

    var body: some View {
        let w = max(CGFloat(clip.duration) * pps, 10)
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(tint)
            thumbStrip(width: w)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 2)
            if isSelected {
                RoundedRectangle(cornerRadius: 6).stroke(Color.white, lineWidth: 2)
            }
        }
        .frame(width: w, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) { if isSelected { TrimHandle(clip: clip, edge: .left, pps: pps) } }
        .overlay(alignment: .trailing) { if isSelected { TrimHandle(clip: clip, edge: .right, pps: pps) } }
        .contentShape(Rectangle())
        .onTapGesture { store.select(.clip(clip.id)) }
        .gesture(moveGesture, including: movable ? .all : .none)
        .offset(x: CGFloat(clip.start) * pps)
    }

    private var label: String {
        let m = store.project.item(clip.mediaID)
        var s = clip.track == .audio ? "♪ " + (m?.name ?? "") : (m?.kind == .image ? "Фото" : "Видео")
        if clip.speed != 1 { s += String(format: " · %.2g×", clip.speed) }
        return s
    }

    @ViewBuilder private func thumbStrip(width: CGFloat) -> some View {
        if let img = store.thumbs[clip.mediaID], clip.track != .audio {
            let tile = max(height, 20)
            let n = min(200, max(1, Int(ceil(width / tile))))
            HStack(spacing: 0) {
                ForEach(0..<n, id: \.self) { _ in
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: tile, height: height)
                        .clipped()
                }
            }
            .frame(width: width, alignment: .leading)
            .clipped()
            .opacity(0.85)
        }
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in
                if moveBase == nil {
                    store.checkpoint()
                    moveBase = clip.start
                    store.select(.clip(clip.id))
                }
                if let b = moveBase {
                    store.updateClip(clip.id) { $0.start = max(0, b + Double(v.translation.width / pps)) }
                }
            }
            .onEnded { _ in moveBase = nil }
    }
}

struct TextBlock: View {
    @EnvironmentObject var store: ProjectStore
    let item: TextItem
    let pps: CGFloat
    let height: CGFloat
    @State private var moveBase: Double?
    @State private var trimBase: TextItem?

    private var isSelected: Bool { store.selection == .text(item.id) }

    var body: some View {
        let w = max(CGFloat(item.duration) * pps, 10)
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Theme.textTrack)
            Text(item.text.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 8)
            if isSelected {
                RoundedRectangle(cornerRadius: 6).stroke(Color.white, lineWidth: 2)
            }
        }
        .frame(width: w, height: height)
        .overlay(alignment: .leading) { if isSelected { handle(.left) } }
        .overlay(alignment: .trailing) { if isSelected { handle(.right) } }
        .contentShape(Rectangle())
        .onTapGesture { store.select(.text(item.id)) }
        .gesture(moveGesture)
        .offset(x: CGFloat(item.start) * pps)
    }

    private func handle(_ edge: TrimEdge) -> some View {
        ZStack {
            Rectangle().fill(Color.clear).frame(width: 28)
            RoundedRectangle(cornerRadius: 3).fill(Color.white).frame(width: 8, height: height - 8)
        }
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in
                    if trimBase == nil { store.checkpoint(); trimBase = item }
                    if let b = trimBase {
                        store.trimText(item.id, base: b, edge: edge, delta: Double(v.translation.width / pps))
                    }
                }
                .onEnded { _ in trimBase = nil }
        )
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in
                if moveBase == nil {
                    store.checkpoint()
                    moveBase = item.start
                    store.select(.text(item.id))
                }
                if let b = moveBase {
                    store.updateText(item.id) { $0.start = max(0, b + Double(v.translation.width / pps)) }
                }
            }
            .onEnded { _ in moveBase = nil }
    }
}

struct TrimHandle: View {
    @EnvironmentObject var store: ProjectStore
    let clip: Clip
    let edge: TrimEdge
    let pps: CGFloat
    @State private var base: Clip?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.clear).frame(width: 28)
            RoundedRectangle(cornerRadius: 3).fill(Color.white).frame(width: 8)
                .padding(.vertical, 4)
        }
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in
                    if base == nil { store.checkpoint(); base = clip }
                    if let b = base {
                        store.trim(clip.id, base: b, edge: edge, delta: Double(v.translation.width / pps))
                    }
                }
                .onEnded { _ in base = nil }
        )
    }
}
