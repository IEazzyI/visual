import SwiftUI
import PhotosUI

enum Tool: String {
    case speed, volume, fade, filter, transform, text, frames

    var title: String {
        switch self {
        case .frames: return "Генерация кадров"
        case .speed: return "Скорость"
        case .volume: return "Громкость"
        case .fade: return "Плавность"
        case .filter: return "Фильтры"
        case .transform: return "Положение"
        case .text: return "Текст"
        }
    }
}

struct EditorView: View {
    @EnvironmentObject var store: ProjectStore
    @State private var tool: Tool?
    @State private var pps: CGFloat = 60
    @State private var pickedMain: [PhotosPickerItem] = []
    @State private var pickedOverlay: [PhotosPickerItem] = []
    @State private var showAudioImporter = false
    @State private var showExport = false

    var body: some View {
        VStack(spacing: 0) {
            TopBar(showExport: $showExport)
            PreviewView()
            TransportBar(player: store.player, pps: $pps)
            TimelinePanel(pps: pps)
                .frame(height: 206)
            bottom
        }
        .background(Theme.bg.ignoresSafeArea())
        .overlay(alignment: .top) { toastView }
        .sheet(isPresented: $showExport) {
            ExportView().environmentObject(store)
        }
        .fileImporter(isPresented: $showAudioImporter, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first {
                Task { await store.importAudio(from: u) }
            }
        }
        .onChange(of: pickedMain) { items in
            guard !items.isEmpty else { return }
            pickedMain = []
            Task { await store.importPicked(items, asOverlay: false) }
        }
        .onChange(of: pickedOverlay) { items in
            guard !items.isEmpty else { return }
            pickedOverlay = []
            Task { await store.importPicked(items, asOverlay: true) }
        }
        .onChange(of: store.selection) { _ in
            // панель инструмента закрывается, если выбрали другой тип объекта
            if let t = tool {
                if t == .text, store.selectedTextID == nil { tool = nil }
                if t != .text, store.selectedClipID == nil { tool = nil }
            }
        }
    }

    @ViewBuilder private var toastView: some View {
        if let g = store.generation {
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: "sparkles")
                    Text("Генерация кадров · \(Int(g.progress * 100))%").font(.footnote.weight(.semibold))
                    Spacer()
                    Button("Отмена") { store.cancelGeneration() }
                        .font(.footnote.weight(.semibold)).foregroundColor(Theme.accent)
                }
                ProgressView(value: g.progress).tint(Theme.accent)
            }
            .padding(12)
            .background(Theme.panel2)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.top, 50)
        } else if store.busy {
            Label("Загрузка…", systemImage: "arrow.down.circle")
                .font(.footnote)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Theme.panel2).clipShape(Capsule())
                .padding(.top, 50)
        } else if let m = store.message {
            Text(m)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.top, 50).padding(.horizontal, 16)
        }
    }

    @ViewBuilder private var bottom: some View {
        if let t = tool {
            ToolPanel(tool: t) { tool = nil }
        } else {
            BottomBar(tool: $tool,
                      pickedMain: $pickedMain,
                      pickedOverlay: $pickedOverlay,
                      showAudioImporter: $showAudioImporter)
        }
    }
}

// MARK: - верхняя панель

struct TopBar: View {
    @EnvironmentObject var store: ProjectStore
    @Binding var showExport: Bool
    @State private var confirmNew = false

    var body: some View {
        HStack(spacing: 10) {
            Menu {
                Button(role: .destructive) { confirmNew = true } label: {
                    Label("Новый проект", systemImage: "doc.badge.plus")
                }
            } label: {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [Theme.accent, Color(hex: "22D3EE")], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 22, height: 22)
                    Text("Visual").font(.headline).foregroundColor(.white)
                }
            }
            Spacer()
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
            Button { store.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!store.canRedo)
            Menu {
                ForEach(AspectOption.allCases) { a in
                    Button { store.setAspect(a) } label: {
                        if store.project.aspect == a { Label(a.title, systemImage: "checkmark") } else { Text(a.title) }
                    }
                }
            } label: {
                Text(store.project.aspect.title)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Button { store.player.pause(); showExport = true } label: {
                Text("Экспорт").font(.footnote.weight(.bold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Theme.accent).foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .disabled(store.project.main.isEmpty || store.generation != nil || store.busy)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(Theme.panel)
        .confirmationDialog("Начать новый проект? Таймлайн будет очищен. Операцию можно отменить, пока приложение открыто.", isPresented: $confirmNew, titleVisibility: .visible) {
            Button("Начать заново", role: .destructive) { store.newProject() }
            Button("Отмена", role: .cancel) {}
        }
    }
}

// MARK: - транспорт

struct TransportBar: View {
    @ObservedObject var player: PlayerController
    @Binding var pps: CGFloat

    var body: some View {
        HStack {
            Text("\(formatTime(player.currentTime)) / \(formatTime(player.duration))")
                .font(.footnote.monospacedDigit())
                .foregroundColor(Theme.muted)
                .frame(minWidth: 110, alignment: .leading)
            Spacer()
            Button { player.seek(0) } label: { Image(systemName: "backward.end.fill") }
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 46, height: 34)
                    .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Spacer()
            Button { pps = max(20, pps / 1.3) } label: { Image(systemName: "minus.magnifyingglass") }
            Button { pps = min(300, pps * 1.3) } label: { Image(systemName: "plus.magnifyingglass") }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(Theme.panel)
    }
}
