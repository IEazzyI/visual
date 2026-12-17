import SwiftUI

struct ExportView: View {
    @EnvironmentObject var store: ProjectStore
    @Environment(\.dismiss) private var dismiss

    enum Phase: Equatable {
        case idle
        case running
        case saving
        case done(URL, saved: Bool)
        case failed(String)
    }

    @State private var phase: Phase = .idle
    @State private var resolution = 1080
    @State private var fps = 30
    @State private var codec = ExportSettings.Codec.hevc
    @State private var bitrate = 0
    @State private var progress = 0.0
    @State private var exportTask: Task<Void, Never>?
    @State private var cancelling = false
    @State private var configured = false
    @State private var notice: String?

    private var active: Bool { phase == .running || phase == .saving }
    private var settings: ExportSettings {
        ExportSettings(scale: CGFloat(resolution) / 1080, fps: fps, codec: codec, bitrateMbps: bitrate)
    }
    private var renderSize: CGSize {
        let size = store.project.aspect.size
        return CGSize(width: (size.width * settings.scale / 2).rounded() * 2,
                      height: (size.height * settings.scale / 2).rounded() * 2)
    }

    var body: some View {
        VStack(spacing: 16) {
            Capsule().fill(Theme.line).frame(width: 40, height: 5).padding(.top, 8)
            HStack {
                Text("Экспорт видео").font(.title3.weight(.bold))
                Spacer()
                if !active {
                    Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                        .foregroundColor(Theme.muted)
                }
            }
            ScrollView { content }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .foregroundColor(.white)
        .background(Theme.bg.ignoresSafeArea())
        .presentationDetents([.large])
        .interactiveDismissDisabled(active)
        .onAppear {
            if !configured {
                fps = ExportSettings.recommendedFPS(for: store.project)
                configured = true
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .idle:
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(Int(renderSize.width)) × \(Int(renderSize.height))   ·   \(fps) FPS")
                        .font(.title2.weight(.semibold)).monospacedDigit()
                    Text("\(formatTime(store.project.duration)) · \(store.project.aspect.title) · \(codec.title)")
                        .font(.footnote).foregroundColor(Theme.muted)
                }
                field("Разрешение") {
                    Picker("Разрешение", selection: $resolution) {
                        ForEach(ExportSettings.resolutions, id: \.self) { r in
                            Text(r == 2160 ? "4K" : "\(r)p").tag(r)
                        }
                    }.pickerStyle(.menu)
                }
                field("Частота кадров") {
                    Picker("FPS", selection: $fps) {
                        ForEach(ExportSettings.frameRates, id: \.self) { Text("\($0) FPS").tag($0) }
                    }.pickerStyle(.menu)
                }
                field("Кодек") {
                    Picker("Кодек", selection: $codec) {
                        ForEach(ExportSettings.Codec.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.menu)
                }
                field("Битрейт") {
                    Picker("Битрейт", selection: $bitrate) {
                        Text("Авто").tag(0)
                        ForEach([4, 6, 8, 12, 16, 20, 25, 30, 40, 50, 60, 80, 100, 150, 200], id: \.self) {
                            Text("\($0) Мбит/с").tag($0)
                        }
                    }.pickerStyle(.menu)
                }
                let estimated = (Double(settings.bitrate(for: renderSize)) + 192_000) * store.project.duration / 8 / 1_000_000
                Text("Примерный размер: \(Int(estimated.rounded())) МБ")
                    .font(.footnote).foregroundColor(Theme.muted)
                if fps > ExportSettings.recommendedFPS(for: store.project) {
                    Label("Высокий FPS сам по себе не дорисовывает движение. Для плавности обработайте нужные клипы инструментом «Кадры».", systemImage: "info.circle")
                        .font(.footnote).foregroundColor(Theme.muted)
                }
                if resolution >= 1440 && fps > 60 {
                    Label("Высокое разрешение и FPS поддерживаются не всеми устройствами. При ошибке уменьшите настройки.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundColor(.orange)
                }
                if let notice { Text(notice).font(.footnote).foregroundColor(Theme.muted) }
                bigButton("Экспортировать", systemImage: "square.and.arrow.down") { start() }
            }
            .padding(.top, 8)
        case .running:
            VStack(spacing: 18) {
                ProgressView(value: progress).tint(Theme.accent)
                Text("\(Int(progress * 100))%").font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(cancelling ? "Отменяю…" : "Рендер и проверка видео")
                    .font(.headline)
                Text("Держите приложение открытым до завершения.")
                    .font(.caption).foregroundColor(Theme.muted)
                Button(role: .cancel) {
                    cancelling = true
                    exportTask?.cancel()
                } label: {
                    Text(cancelling ? "Отмена…" : "Отменить экспорт")
                        .frame(maxWidth: .infinity).padding(12)
                        .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(cancelling)
            }
            .padding(.top, 30)
        case .saving:
            VStack(spacing: 14) {
                ProgressView().tint(Theme.accent)
                Text("Видео проверено. Сохраняю в «Фото»…").font(.headline)
            }.padding(.top, 30)
        case .done(let url, let saved):
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundColor(Color(hex: "32D74B"))
                Text(saved ? "Видео сохранено в «Фото»" : "Видео готово").font(.headline)
                Text("\(Int(renderSize.width)) × \(Int(renderSize.height)) · \(fps) FPS")
                    .font(.footnote).foregroundColor(Theme.muted)
                ShareLink(item: url) {
                    Label("Поделиться", systemImage: "square.and.arrow.up")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                Button("Закрыть") { dismiss() }.foregroundColor(Theme.accent)
            }.padding(.top, 20)
        case .failed(let text):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 36)).foregroundColor(.orange)
                Text(text).font(.footnote).multilineTextAlignment(.center)
                bigButton("Изменить настройки", systemImage: "slider.horizontal.3") { phase = .idle }
            }.padding(.top, 20)
        }
    }

    private func field<V: View>(_ label: String, @ViewBuilder controls: () -> V) -> some View {
        HStack {
            Text(label).font(.subheadline.weight(.medium))
            Spacer()
            controls().tint(Theme.accent)
        }
        .padding(12).background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 12))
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
        cancelling = false
        notice = nil
        progress = 0
        let project = store.project
        let options = settings
        exportTask = Task {
            do {
                let url = try await Exporter.export(project: project, settings: options) { p in
                    DispatchQueue.main.async {
                        if phase == .running { progress = max(progress, p) }
                    }
                }
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: url)
                    throw CancellationError()
                }
                phase = .saving
                var saved = false
                do {
                    try await Exporter.saveToPhotos(url)
                    saved = true
                } catch {
                    saved = false
                }
                phase = .done(url, saved: saved)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    phase = .idle
                    notice = "Экспорт отменён."
                } else {
                    phase = .failed(error.localizedDescription)
                }
            }
            exportTask = nil
            cancelling = false
        }
    }
}
