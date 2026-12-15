import SwiftUI

struct ExportView: View {
    @EnvironmentObject var store: ProjectStore
    @Environment(\.dismiss) private var dismiss

    enum Phase: Equatable {
        case idle
        case running
        case done(URL, saved: Bool)
        case failed(String)
    }

    @State private var phase: Phase = .idle
    @State private var quality = 1          // 0 = 720p, 1 = 1080p
    @State private var progress = 0.0

    var body: some View {
        VStack(spacing: 18) {
            Capsule().fill(Theme.line).frame(width: 40, height: 5).padding(.top, 8)
            Text("Экспорт видео").font(.title3.weight(.bold))
            content
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .foregroundColor(.white)
        .background(Theme.bg.ignoresSafeArea())
        .presentationDetents([.medium])
        .interactiveDismissDisabled(phase == .running)
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .idle:
            VStack(spacing: 16) {
                Picker("Качество", selection: $quality) {
                    Text("720p").tag(0)
                    Text("1080p").tag(1)
                }
                .pickerStyle(.segmented)
                Text("Длительность: \(formatTime(store.project.duration)) · формат \(store.project.aspect.title)")
                    .font(.footnote).foregroundColor(Theme.muted)
                bigButton("Экспортировать", systemImage: "square.and.arrow.down") { start() }
            }
        case .running:
            VStack(spacing: 14) {
                ProgressView(value: progress).tint(Theme.accent)
                Text("Собираю видео… \(Int(progress * 100))%").font(.footnote).foregroundColor(Theme.muted)
                Text("Не закрывайте приложение, пока идёт экспорт.").font(.caption).foregroundColor(Theme.muted)
            }
        case .done(let url, let saved):
            VStack(spacing: 14) {
                Image(systemName: saved ? "checkmark.circle.fill" : "checkmark.circle")
                    .font(.system(size: 44)).foregroundColor(Color(hex: "32D74B"))
                Text(saved ? "Видео сохранено в «Фото»" : "Видео готово").font(.headline)
                ShareLink(item: url) {
                    Label("Поделиться", systemImage: "square.and.arrow.up")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                Button("Закрыть") { dismiss() }.foregroundColor(Theme.accent)
            }
        case .failed(let text):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 36)).foregroundColor(.orange)
                Text(text).font(.footnote).multilineTextAlignment(.center)
                bigButton("Повторить", systemImage: "arrow.clockwise") { start() }
            }
        }
    }

    private func bigButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(Theme.accent).clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func start() {
        phase = .running
        progress = 0
        let project = store.project
        let scale: CGFloat = quality == 0 ? 2.0 / 3.0 : 1
        Task {
            do {
                let url = try await Exporter.export(project: project, scale: scale) { p in
                    DispatchQueue.main.async { progress = p }
                }
                var saved = false
                do {
                    try await Exporter.saveToPhotos(url)
                    saved = true
                } catch {
                    saved = false
                }
                await MainActor.run { phase = .done(url, saved: saved) }
            } catch {
                await MainActor.run { phase = .failed(error.localizedDescription) }
            }
        }
    }
}
