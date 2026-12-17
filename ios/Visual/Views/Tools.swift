import SwiftUI
import PhotosUI

// MARK: - нижняя панель с кнопками

struct ToolLabel: View {
    let icon: String
    let title: String
    var tint: Color = .white

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 20))
            Text(title).font(.system(size: 10))
        }
        .foregroundColor(tint)
        .frame(width: 64, height: 50)
    }
}

struct ToolButton: View {
    let icon: String
    let title: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) { ToolLabel(icon: icon, title: title, tint: tint) }
    }
}

struct BottomBar: View {
    @EnvironmentObject var store: ProjectStore
    @Binding var tool: Tool?
    @Binding var pickedMain: [PhotosPickerItem]
    @Binding var pickedOverlay: [PhotosPickerItem]
    @Binding var showAudioImporter: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                if let id = store.selectedClipID, let c = store.clip(id) {
                    clipTools(id: id, clip: c)
                } else if store.selectedTextID != nil {
                    textTools
                } else {
                    addTools
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 62)
        .background(Theme.panel)
    }

    @ViewBuilder private var addTools: some View {
        PhotosPicker(selection: $pickedMain, maxSelectionCount: 20, matching: .any(of: [.videos, .images])) {
            ToolLabel(icon: "plus.rectangle.on.rectangle", title: "Медиа")
        }
        PhotosPicker(selection: $pickedOverlay, maxSelectionCount: 10, matching: .any(of: [.videos, .images])) {
            ToolLabel(icon: "rectangle.inset.filled.on.rectangle", title: "Накладка")
        }
        ToolButton(icon: "textformat", title: "Текст") {
            store.addText()
            tool = .text
        }
        ToolButton(icon: "face.smiling", title: "Стикер") {
            store.addText("😀", size: 0.16, posY: 0.5, duration: 2.5, shadow: false)
            tool = .text
        }
        ToolButton(icon: "music.note", title: "Звук") { showAudioImporter = true }
    }

    @ViewBuilder private func clipTools(id: UUID, clip c: Clip) -> some View {
        ToolButton(icon: "scissors", title: "Разделить") { store.splitAtPlayhead() }
        if c.track != .audio {
            ToolButton(icon: "wand.and.stars", title: "Фильтры") { tool = .filter }
            ToolButton(icon: "arrow.up.left.and.arrow.down.right", title: "Положение") { tool = .transform }
        }
        ToolButton(icon: "speedometer", title: "Скорость") { tool = .speed }
        if store.project.item(c.mediaID)?.kind == .video {
            ToolButton(icon: "sparkles", title: "Кадры") { tool = .frames }
        }
        if store.project.item(c.mediaID)?.hasAudio ?? false {
            ToolButton(icon: "speaker.wave.2", title: "Громкость") { tool = .volume }
        }
        ToolButton(icon: "waveform.path", title: "Плавность") { tool = .fade }
        if c.track == .main {
            ToolButton(icon: "arrow.left", title: "Влево") { store.moveMain(-1) }
            ToolButton(icon: "arrow.right", title: "Вправо") { store.moveMain(1) }
        }
        ToolButton(icon: "doc.on.doc", title: "Копия") { store.duplicateSelected() }
        ToolButton(icon: "trash", title: "Удалить", tint: Color(hex: "FF453A")) { store.deleteSelected() }
    }

    @ViewBuilder private var textTools: some View {
        ToolButton(icon: "pencil", title: "Изменить") { tool = .text }
        ToolButton(icon: "doc.on.doc", title: "Копия") { store.duplicateSelected() }
        ToolButton(icon: "trash", title: "Удалить", tint: Color(hex: "FF453A")) { store.deleteSelected() }
    }
}

// MARK: - панель настроек

struct ToolPanel: View {
    @EnvironmentObject var store: ProjectStore
    let tool: Tool
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tool.title).font(.headline)
                Spacer()
                Button("Готово", action: close).font(.subheadline.weight(.semibold)).foregroundColor(Theme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
            ScrollView {
                content
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
            .frame(maxHeight: 230)
        }
        .foregroundColor(.white)
        .background(Theme.panel)
    }

    @ViewBuilder private var content: some View {
        switch tool {
        case .text:
            if let id = store.selectedTextID { TextPanel(id: id) }
        case .speed:
            if let id = store.selectedClipID { SpeedPanel(id: id) }
        case .volume:
            if let id = store.selectedClipID { VolumePanel(id: id) }
        case .fade:
            if let id = store.selectedClipID { FadePanel(id: id) }
        case .filter:
            if let id = store.selectedClipID { FilterPanel(id: id) }
        case .transform:
            if let id = store.selectedClipID { TransformPanel(id: id) }
        case .frames:
            if let id = store.selectedClipID { FrameGenPanel(id: id) }
        }
    }
}

struct FrameGenPanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID
    @State private var target = 60
    @State private var quality = RifeGenerator.Quality.fast

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let g = store.generation, g.clipID == id {
                ProgressView(value: g.progress).tint(Theme.accent)
                HStack {
                    Text("Дорисовываю кадры… \(Int(g.progress * 100))%")
                        .font(.footnote.monospacedDigit())
                    Spacer()
                    Button("Отмена") { store.cancelGeneration() }
                        .font(.footnote.weight(.semibold)).foregroundColor(Theme.accent)
                }
                Text("Можно закрыть панель: процесс продолжится, прогресс виден вверху экрана.")
                    .font(.caption).foregroundColor(Theme.muted)
            } else {
                let fps = store.clip(id).flatMap { store.project.item($0.mediaID)?.fps } ?? 30
                Text("Нейросеть достроит кадры до выбранной частоты: видео станет плавнее, а замедление перестанет дёргаться. Результат можно отменить кнопкой «Отменить».")
                    .font(.footnote).foregroundColor(Theme.muted)
                let options = RifeGenerator.fpsOptions.filter { Double($0) > fps + 0.5 }
                if options.isEmpty {
                    Text("Клип уже имеет максимальную поддерживаемую частоту кадров.")
                        .font(.footnote).foregroundColor(Theme.muted)
                }
                HStack {
                    Text("Частота кадров").font(.footnote)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { options.contains(target) ? target : (options.first ?? 120) },
                        set: { target = $0 }
                    )) {
                        ForEach(options, id: \.self) { Text("\($0) FPS").tag($0) }
                    }
                    .disabled(options.isEmpty)
                    .tint(Theme.accent)
                }
                Picker("Качество", selection: $quality) {
                    ForEach(RifeGenerator.Quality.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("Нейросеть RIFE, как в скрин-рекордере. «Баланс» и «Максимум» намного тяжелее «Быстро»: на длинных клипах могут идти очень долго. Держи приложение открытым.")
                    .font(.caption).foregroundColor(Theme.muted)
                Button {
                    guard let chosen = options.contains(target) ? target : options.first else { return }
                    store.generateFrames(for: id, targetFPS: chosen, quality: quality)
                } label: {
                    Label("Сгенерировать кадры", systemImage: "sparkles")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(Theme.accent).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .disabled(store.generation != nil || options.isEmpty || store.busy)
            }
        }
    }
}

struct LabeledSlider: View {
    @EnvironmentObject var store: ProjectStore
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var format: (Double) -> String = { String(format: "%.2f", $0) }

    var body: some View {
        HStack {
            Text(title).font(.footnote).foregroundColor(Theme.muted)
                .frame(width: 92, alignment: .leading)
            Slider(value: $value, in: range, onEditingChanged: { editing in
                if editing { store.checkpoint() }
            })
            .tint(Theme.accent)
            Text(format(value)).font(.footnote.monospacedDigit())
                .frame(width: 54, alignment: .trailing)
        }
    }
}

struct SpeedPanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledSlider(title: "Скорость", value: store.clipBinding(id, \.speed, 1), range: 0.25...4,
                          format: { String(format: "%.2f×", $0) })
            HStack {
                ForEach([0.5, 1.0, 1.5, 2.0, 3.0], id: \.self) { v in
                    Button {
                        store.checkpoint()
                        store.updateClip(id) { $0.speed = v }
                    } label: {
                        Text(String(format: "%g×", v))
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }
}

struct VolumePanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID

    var body: some View {
        LabeledSlider(title: "Громкость", value: store.clipBinding(id, \.volume, 1), range: 0...2,
                      format: { String(format: "%.0f%%", $0 * 100) })
    }
}

struct FadePanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID

    var body: some View {
        VStack(spacing: 12) {
            LabeledSlider(title: "Появление", value: store.clipBinding(id, \.fadeIn, 0), range: 0...3,
                          format: { String(format: "%.1f с", $0) })
            LabeledSlider(title: "Затухание", value: store.clipBinding(id, \.fadeOut, 0), range: 0...3,
                          format: { String(format: "%.1f с", $0) })
        }
    }
}

struct FilterPanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(FilterPreset.allCases) { f in
                        let on = store.clip(id)?.filter == f
                        Button {
                            store.checkpoint()
                            store.updateClip(id) { $0.filter = f }
                        } label: {
                            Text(f.title)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(on ? Theme.accent : Theme.panel2)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
            LabeledSlider(title: "Яркость", value: store.clipBinding(id, \.brightness, 0), range: -0.5...0.5)
            LabeledSlider(title: "Контраст", value: store.clipBinding(id, \.contrast, 1), range: 0.5...1.5)
            LabeledSlider(title: "Насыщенность", value: store.clipBinding(id, \.saturation, 1), range: 0...2)
        }
    }
}

struct TransformPanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledSlider(title: "Размер", value: store.clipBinding(id, \.scale, 1), range: 0.1...4,
                          format: { String(format: "%.0f%%", $0 * 100) })
            LabeledSlider(title: "Поворот", value: store.clipBinding(id, \.rotation, 0), range: -180...180,
                          format: { String(format: "%.0f°", $0) })
            LabeledSlider(title: "Прозрачность", value: store.clipBinding(id, \.opacity, 1), range: 0...1,
                          format: { String(format: "%.0f%%", $0 * 100) })
            LabeledSlider(title: "По горизонтали", value: store.clipBinding(id, \.posX, 0.5), range: -0.2...1.2)
            LabeledSlider(title: "По вертикали", value: store.clipBinding(id, \.posY, 0.5), range: -0.2...1.2)
            Button {
                store.fillFrame(id)
            } label: {
                Label("Заполнить кадр", systemImage: "rectangle.expand.vertical")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Theme.panel2).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text("Двигать и менять размер можно прямо на превью: пальцем и щипком.")
                .font(.caption).foregroundColor(Theme.muted)
        }
    }
}

struct TextPanel: View {
    @EnvironmentObject var store: ProjectStore
    let id: UUID
    private let swatches = ["FFFFFF", "000000", "FFD60A", "FF453A", "FF9F0A", "32D74B", "64D2FF", "0A84FF", "BF5AF2", "FF375F"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Текст", text: store.textBinding(id, \.text, ""), axis: .vertical)
                .lineLimit(1...3)
                .padding(10)
                .background(Theme.panel2)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onTapGesture { store.checkpoint() }
            LabeledSlider(title: "Размер", value: store.textBinding(id, \.size, 0.07), range: 0.02...0.3,
                          format: { String(format: "%.0f%%", $0 * 100) })
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(swatches, id: \.self) { hex in
                        let on = store.text(id)?.colorHex == hex
                        Button {
                            store.checkpoint()
                            store.updateText(id) { $0.colorHex = hex }
                        } label: {
                            Circle().fill(Color(hex: hex)).frame(width: 30, height: 30)
                                .overlay(Circle().stroke(on ? Theme.accent : Theme.line, lineWidth: on ? 3 : 1))
                        }
                    }
                }
            }
            HStack {
                toggle("Жирный", \.bold)
                toggle("Тень", \.shadow)
                toggle("Контур", \.outline)
                toggle("Плашка", \.box)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(TextAnim.allCases) { a in
                        let on = store.text(id)?.anim == a
                        Button {
                            store.checkpoint()
                            store.updateText(id) { $0.anim = a }
                        } label: {
                            Text(a.title)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(on ? Theme.accent : Theme.panel2)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
            LabeledSlider(title: "По горизонтали", value: store.textBinding(id, \.posX, 0.5), range: 0...1)
            LabeledSlider(title: "По вертикали", value: store.textBinding(id, \.posY, 0.75), range: 0...1)
        }
    }

    private func toggle(_ title: String, _ kp: WritableKeyPath<TextItem, Bool>) -> some View {
        let on = store.text(id)?[keyPath: kp] ?? false
        return Button {
            store.checkpoint()
            store.updateText(id) { $0[keyPath: kp] = !on }
        } label: {
            Text(title)
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(on ? Theme.accent : Theme.panel2)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
