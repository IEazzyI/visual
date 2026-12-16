import SwiftUI
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

enum Selection: Equatable {
    case clip(UUID)
    case text(UUID)
}

enum TrimEdge {
    case left, right
}

final class ProjectStore: ObservableObject {
    @Published var project = Project()
    @Published var selection: Selection?
    @Published var thumbs: [UUID: UIImage] = [:]
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var busy = false
    @Published var message: String?
    @Published var generation: GenerationState?

    struct GenerationState: Equatable {
        var clipID: UUID
        var progress: Double
        var factor: Int
    }

    let player = PlayerController()
    private var genTask: Task<Void, Never>?

    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var rebuildWork: DispatchWorkItem?
    private var saveWork: DispatchWorkItem?

    init() {
        load()
    }

    // MARK: - выбор

    var selectedClipID: UUID? {
        if case .clip(let id)? = selection { return id }
        return nil
    }

    var selectedTextID: UUID? {
        if case .text(let id)? = selection { return id }
        return nil
    }

    func select(_ s: Selection?) { selection = s }

    func toast(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }

    // MARK: - изменения и история

    func checkpoint() {
        undoStack.append(project)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        syncUndoFlags()
    }

    private func syncUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(project)
        project = prev
        fixSelection()
        changed()
        syncUndoFlags()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        project = next
        fixSelection()
        changed()
        syncUndoFlags()
    }

    private func fixSelection() {
        switch selection {
        case .clip(let id)?:
            if clip(id) == nil { selection = nil }
        case .text(let id)?:
            if text(id) == nil { selection = nil }
        case nil:
            break
        }
    }

    /// Вызывается после любой правки: нормализует проект, сохраняет и обновляет превью.
    private func changed() {
        project.normalize()
        scheduleSave()
        scheduleRebuild()
    }

    func mutate(_ f: (inout Project) -> Void) {
        checkpoint()
        f(&project)
        changed()
    }

    func clip(_ id: UUID) -> Clip? {
        (project.main + project.overlays + project.audios).first { $0.id == id }
    }

    func text(_ id: UUID) -> TextItem? {
        project.texts.first { $0.id == id }
    }

    /// Живая правка без записи в историю (для ползунков и жестов; checkpoint вызывается в начале жеста).
    func updateClip(_ id: UUID, _ f: (inout Clip) -> Void) {
        if let i = project.main.firstIndex(where: { $0.id == id }) {
            f(&project.main[i])
        } else if let i = project.overlays.firstIndex(where: { $0.id == id }) {
            f(&project.overlays[i])
        } else if let i = project.audios.firstIndex(where: { $0.id == id }) {
            f(&project.audios[i])
        }
        changed()
    }

    func updateText(_ id: UUID, _ f: (inout TextItem) -> Void) {
        if let i = project.texts.firstIndex(where: { $0.id == id }) {
            f(&project.texts[i])
        }
        changed()
    }

    func clipBinding<T>(_ id: UUID, _ kp: WritableKeyPath<Clip, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { self.clip(id)?[keyPath: kp] ?? fallback },
                set: { v in self.updateClip(id) { $0[keyPath: kp] = v } })
    }

    func textBinding<T>(_ id: UUID, _ kp: WritableKeyPath<TextItem, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { self.text(id)?[keyPath: kp] ?? fallback },
                set: { v in self.updateText(id) { $0[keyPath: kp] = v } })
    }

    // MARK: - перестройка превью и сохранение

    private func scheduleRebuild() {
        rebuildWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.player.load(project: self.project)
        }
        rebuildWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    func rebuildNow() {
        rebuildWork?.cancel()
        player.load(project: project)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    func saveNow() {
        guard let data = try? JSONEncoder().encode(project) else { return }
        try? data.write(to: Storage.projectURL, options: .atomic)
    }

    private func load() {
        guard let data = try? Data(contentsOf: Storage.projectURL),
              var p = try? JSONDecoder().decode(Project.self, from: data) else { return }
        let fm = FileManager.default
        p.media = p.media.filter { fm.fileExists(atPath: Storage.url($0.fileName).path) }
        let ids = Set(p.media.map { $0.id })
        p.main.removeAll { !ids.contains($0.mediaID) }
        p.overlays.removeAll { !ids.contains($0.mediaID) }
        p.audios.removeAll { !ids.contains($0.mediaID) }
        p.normalize()
        project = p
        for m in p.media { loadThumb(m) }
        rebuildNow()
    }

    func newProject() {
        pauseIfNeeded()
        checkpoint()
        for m in project.media { try? FileManager.default.removeItem(at: Storage.url(m.fileName)) }
        project = Project(aspect: project.aspect)
        selection = nil
        thumbs = [:]
        changed()
    }

    private func pauseIfNeeded() { player.pause() }

    // MARK: - импорт

    func loadThumb(_ item: MediaItem) {
        guard item.kind != .audio else { return }
        Task.detached {
            let asset = AVURLAsset(url: Storage.url(item.fileName))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 240, height: 240)
            let time = CMTime(seconds: min(0.1, item.duration / 2), preferredTimescale: 600)
            if let result = try? await gen.image(at: time) {
                let ui = UIImage(cgImage: result.image)
                await MainActor.run { self.thumbs[item.id] = ui }
            }
        }
    }

    func importPicked(_ items: [PhotosPickerItem], asOverlay: Bool) async {
        await MainActor.run { self.busy = true }
        for picked in items {
            do {
                let isVideo = picked.supportedContentTypes.contains { $0.conforms(to: .movie) }
                let media: MediaItem
                if isVideo {
                    guard let movie = try await picked.loadTransferable(type: MovieFile.self) else { continue }
                    media = try await MediaProbe.probe(url: movie.url, name: "Видео", kind: .video)
                } else {
                    guard let data = try await picked.loadTransferable(type: Data.self),
                          let img = UIImage(data: data) else { continue }
                    let fileName = UUID().uuidString + ".mov"
                    try await ImageVideoMaker.make(from: img, to: Storage.url(fileName), seconds: 10)
                    media = MediaItem(name: "Фото", kind: .image, fileName: fileName, duration: 10,
                                      width: Double(img.size.width), height: Double(img.size.height), hasAudio: false)
                }
                await MainActor.run {
                    self.add(media: media, asOverlay: asOverlay)
                }
            } catch {
                await MainActor.run { self.toast("Не удалось импортировать: \(error.localizedDescription)") }
            }
        }
        await MainActor.run { self.busy = false }
    }

    func importAudio(from url: URL) async {
        await MainActor.run { self.busy = true }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
            let dest = Storage.url(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: url, to: dest)
            let name = url.deletingPathExtension().lastPathComponent
            let media = try await MediaProbe.probe(url: dest, name: name, kind: .audio)
            await MainActor.run { self.addAudio(media) }
        } catch {
            await MainActor.run { self.toast("Не удалось добавить звук: \(error.localizedDescription)") }
        }
        await MainActor.run { self.busy = false }
    }

    func add(media: MediaItem, asOverlay: Bool) {
        checkpoint()
        project.media.append(media)
        let dur = media.kind == .image ? 4 : media.duration
        var clip = Clip(mediaID: media.id, track: asOverlay ? .overlay : .main, sourceDuration: dur)
        if asOverlay {
            clip.start = player.currentTime
            clip.scale = 0.4
            clip.posX = 0.72
            clip.posY = 0.22
            project.overlays.append(clip)
        } else {
            project.main.append(clip)
        }
        selection = .clip(clip.id)
        loadThumb(media)
        changed()
    }

    func addAudio(_ media: MediaItem) {
        checkpoint()
        project.media.append(media)
        let clip = Clip(mediaID: media.id, track: .audio, start: player.currentTime, sourceDuration: media.duration)
        project.audios.append(clip)
        selection = .clip(clip.id)
        changed()
    }

    func addText(_ text: String = "Ваш текст", size: Double = 0.07, posY: Double = 0.75, duration: Double = 3, shadow: Bool = true) {
        checkpoint()
        let item = TextItem(text: text, start: player.currentTime, duration: duration, size: size,
                            posY: posY, shadow: shadow)
        project.texts.append(item)
        selection = .text(item.id)
        changed()
    }

    // MARK: - редактирование

    private func locate(_ id: UUID) -> (TrackKind, Int)? {
        if let i = project.main.firstIndex(where: { $0.id == id }) { return (.main, i) }
        if let i = project.overlays.firstIndex(where: { $0.id == id }) { return (.overlay, i) }
        if let i = project.audios.firstIndex(where: { $0.id == id }) { return (.audio, i) }
        return nil
    }

    func splitAtPlayhead() {
        let t = player.currentTime
        var target: (TrackKind, Int)?
        if let id = selectedClipID, let loc = locate(id), let c = clip(id),
           t > c.start + 0.1, t < c.end - 0.1 {
            target = loc
        } else if let i = project.main.firstIndex(where: { t > $0.start + 0.1 && t < $0.end - 0.1 }) {
            target = (.main, i)
        }
        guard let (track, idx) = target else {
            toast("Поставьте указатель внутри клипа")
            return
        }
        var newID: UUID?
        mutate { p in
            func split(_ c: Clip) -> (Clip, Clip) {
                var left = c
                var right = c
                let local = (t - c.start) * c.speed
                left.sourceDuration = local
                left.fadeOut = 0
                right.id = UUID()
                right.sourceStart = c.sourceStart + local
                right.sourceDuration = c.sourceDuration - local
                right.start = t
                right.fadeIn = 0
                return (left, right)
            }
            switch track {
            case .main:
                let (l, r) = split(p.main[idx])
                p.main[idx] = l
                p.main.insert(r, at: idx + 1)
                newID = r.id
            case .overlay:
                let (l, r) = split(p.overlays[idx])
                p.overlays[idx] = l
                p.overlays.insert(r, at: idx + 1)
                newID = r.id
            case .audio:
                let (l, r) = split(p.audios[idx])
                p.audios[idx] = l
                p.audios.insert(r, at: idx + 1)
                newID = r.id
            }
        }
        if let n = newID { selection = .clip(n) }
    }

    func deleteSelected() {
        guard let sel = selection else { return }
        mutate { p in
            switch sel {
            case .clip(let id):
                p.main.removeAll { $0.id == id }
                p.overlays.removeAll { $0.id == id }
                p.audios.removeAll { $0.id == id }
            case .text(let id):
                p.texts.removeAll { $0.id == id }
            }
        }
        selection = nil
    }

    func duplicateSelected() {
        guard let sel = selection else { return }
        var newSel: Selection?
        mutate { p in
            switch sel {
            case .clip(let id):
                if let i = p.main.firstIndex(where: { $0.id == id }) {
                    var c = p.main[i]
                    c.id = UUID()
                    p.main.insert(c, at: i + 1)
                    newSel = .clip(c.id)
                } else if let i = p.overlays.firstIndex(where: { $0.id == id }) {
                    var c = p.overlays[i]
                    c.id = UUID()
                    c.start = c.end
                    p.overlays.append(c)
                    newSel = .clip(c.id)
                } else if let i = p.audios.firstIndex(where: { $0.id == id }) {
                    var c = p.audios[i]
                    c.id = UUID()
                    c.start = c.end
                    p.audios.append(c)
                    newSel = .clip(c.id)
                }
            case .text(let id):
                if let t = p.texts.first(where: { $0.id == id }) {
                    var n = t
                    n.id = UUID()
                    n.start = t.end
                    p.texts.append(n)
                    newSel = .text(n.id)
                }
            }
        }
        if let n = newSel { selection = n }
    }

    func moveMain(_ delta: Int) {
        guard let id = selectedClipID, let i = project.main.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard project.main.indices.contains(j) else { return }
        mutate { $0.main.swapAt(i, j) }
    }

    func setAspect(_ a: AspectOption) {
        guard a != project.aspect else { return }
        mutate { $0.aspect = a }
    }

    /// Растягивает клип так, чтобы он закрыл весь кадр (без чёрных полос).
    func fillFrame(_ id: UUID) {
        guard let c = clip(id), let m = project.item(c.mediaID), m.width > 0, m.height > 0 else { return }
        let size = project.aspect.size
        let fit = min(size.width / m.width, size.height / m.height)
        let fill = max(size.width / m.width, size.height / m.height)
        checkpoint()
        updateClip(id) { $0.scale = fill / fit; $0.posX = 0.5; $0.posY = 0.5 }
    }

    func position(of sel: Selection) -> CGPoint? {
        switch sel {
        case .clip(let id):
            guard let c = clip(id), c.track != .audio else { return nil }
            return CGPoint(x: c.posX, y: c.posY)
        case .text(let id):
            guard let t = text(id) else { return nil }
            return CGPoint(x: t.posX, y: t.posY)
        }
    }

    func setPosition(_ sel: Selection, x: Double, y: Double) {
        let cx = min(max(x, -0.2), 1.2)
        let cy = min(max(y, -0.2), 1.2)
        switch sel {
        case .clip(let id): updateClip(id) { $0.posX = cx; $0.posY = cy }
        case .text(let id): updateText(id) { $0.posX = cx; $0.posY = cy }
        }
    }

    // MARK: - генерация кадров

    func generateFrames(for id: UUID, targetFPS: Int, quality: RifeGenerator.Quality) {
        guard generation == nil, let c = clip(id), let m = project.item(c.mediaID), m.kind == .video else { return }
        player.pause()
        generation = GenerationState(clipID: id, progress: 0, factor: targetFPS)
        let fileName = UUID().uuidString + ".mov"
        let src = Storage.url(m.fileName)
        let out = Storage.url(fileName)
        let report: (Double) -> Void = { p in
            DispatchQueue.main.async {
                if self.generation?.clipID == id { self.generation?.progress = p }
            }
        }
        genTask = Task {
            do {
                var note: String?
                let result: (duration: Double, fps: Double, hasAudio: Bool)
                do {
                    let r = try await RifeGenerator.generate(
                        source: src, start: c.sourceStart, duration: c.sourceDuration, targetFPS: targetFPS,
                        quality: quality, hasAudio: m.hasAudio, output: out, progress: report)
                    result = (r.duration, r.fps, r.hasAudio)
                } catch let e as RifeGenerator.ModelError {
                    // нейросеть недоступна на этом устройстве: запасной вариант без неё
                    note = "Нейросеть RIFE недоступна (\(e.message)), кадры построены запасным способом."
                    let factor = max(2, min(8, Int((Double(targetFPS) / max(m.fps, 1)).rounded())))
                    let r = try await FrameGenerator.generate(
                        source: src, start: c.sourceStart, duration: c.sourceDuration, factor: factor,
                        hasAudio: m.hasAudio, output: out, progress: report)
                    result = (r.duration, r.fps, r.hasAudio)
                }
                await MainActor.run { self.finishGeneration(id: id, original: c, source: m, fileName: fileName, result: result, note: note) }
            } catch is CancellationError {
                await MainActor.run {
                    self.generation = nil
                    self.toast("Генерация кадров отменена")
                }
            } catch {
                await MainActor.run {
                    self.generation = nil
                    self.toast("Не удалось создать кадры: \(error.localizedDescription)")
                }
            }
        }
    }

    func cancelGeneration() {
        genTask?.cancel()
    }

    private func finishGeneration(id: UUID, original: Clip, source: MediaItem, fileName: String,
                                  result: (duration: Double, fps: Double, hasAudio: Bool), note: String?) {
        generation = nil
        // если клип за это время изменили или удалили, результат не подставляем
        guard let now = clip(id), now.mediaID == original.mediaID,
              now.sourceStart == original.sourceStart, now.sourceDuration == original.sourceDuration else {
            try? FileManager.default.removeItem(at: Storage.url(fileName))
            toast("Клип изменили во время генерации — результат отброшен")
            return
        }
        let media = MediaItem(name: source.name, kind: .video, fileName: fileName, duration: result.duration,
                              width: source.width, height: source.height,
                              hasAudio: result.hasAudio, fps: result.fps)
        checkpoint()
        project.media.append(media)
        updateClip(id) {
            $0.mediaID = media.id
            $0.sourceStart = 0
            $0.sourceDuration = result.duration
        }
        loadThumb(media)
        toast(note ?? "Готово: \(Int(result.fps)) кадров/с")
    }

    // MARK: - обрезка краёв

    func trim(_ id: UUID, base: Clip, edge: TrimEdge, delta: Double) {
        guard let item = project.item(base.mediaID) else { return }
        updateClip(id) { c in
            switch edge {
            case .left:
                var d = delta * base.speed
                d = max(d, -base.sourceStart)
                if base.track != .main { d = max(d, -base.start * base.speed) }
                d = min(d, base.sourceDuration - 0.2)
                c.sourceStart = base.sourceStart + d
                c.sourceDuration = base.sourceDuration - d
                if base.track != .main { c.start = max(0, base.start + d / base.speed) }
            case .right:
                var nd = base.sourceDuration + delta * base.speed
                nd = min(nd, item.duration - base.sourceStart)
                nd = max(nd, 0.2)
                c.sourceDuration = nd
            }
        }
    }

    func trimText(_ id: UUID, base: TextItem, edge: TrimEdge, delta: Double) {
        updateText(id) { t in
            switch edge {
            case .left:
                let d = min(max(delta, -base.start), base.duration - 0.3)
                t.start = base.start + d
                t.duration = base.duration - d
            case .right:
                t.duration = max(0.3, base.duration + delta)
            }
        }
    }
}
