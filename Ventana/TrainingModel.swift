import Foundation
import Combine
import AVFoundation
import Photos
import UIKit

/// Trainingen op de iPhone: filmt de hele training in stukken, ontvangt de slagen van de Watch,
/// bewaart alles en start na afloop de analyse.
@MainActor
final class TrainingModel: ObservableObject {
    @Published private(set) var sessions: [TrainingSession] = []
    @Published private(set) var activeID: String?
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?          // analyse, 0…1
    @Published private(set) var analyzingID: String?
    @Published private(set) var learner = StrokeLearner()
    @Published private(set) var savingVideo = false

    private let recorder: CameraRecorder
    private let link: WatchLink
    private var partTask: Task<Date, Never>?
    private var analysisTask: Task<Void, Never>?
    private var startedRecorder = false
    private var filming = false
    private var partFrom = Date()
    /// Begin van het laatste stuk van een net gestopte training, zolang dat nog bewaard wordt.
    private var finishingFrom: Date?

    /// Zo lang is een videobestand. Loopt de app vast, dan ben je hooguit dit laatste stuk kwijt.
    private let partLength: TimeInterval = 300

    nonisolated static let root: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Training", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let learnerFile = root.appendingPathComponent("learner.json")

    nonisolated static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    nonisolated static func url(_ part: VideoPart, in id: String) -> URL { folder(id).appendingPathComponent(part.file) }

    init(recorder: CameraRecorder, link: WatchLink) {
        self.recorder = recorder
        self.link = link
        load()
        cleanup()
    }

    var active: TrainingSession? { sessions.first { $0.id == activeID } }
    var isActive: Bool { activeID != nil }

    // MARK: - Begin en einde

    /// `fromWatch`: de Watch is al begonnen en hoeft geen opdracht meer te krijgen.
    func start(at time: Date = Date(), place: String? = nil, fromWatch: Bool = false) {
        guard activeID == nil else { return }
        var session = TrainingSession(start: time)
        session.place = place
        try? FileManager.default.createDirectory(at: Self.folder(session.id), withIntermediateDirectories: true)
        sessions.append(session)
        activeID = session.id
        filming = TrainingSettings.on("training.film")
        if filming {
            startedRecorder = !recorder.isRecording
            recorder.setPowerSaver(TrainingSettings.on("training.saver"))
            if startedRecorder { recorder.start() }
            partFrom = max(time, Date().addingTimeInterval(-2))
            recorder.keepFootage(from: finishingFrom ?? partFrom)
            runParts(session.id)
            if let free = CameraRecorder.freeSpaceGB(), free < 12 {
                status = String(localized: "⚠️ Only \(Int(free)) GB free: room for about \(Int(free / 10 * 60)) min of training")
            } else {
                status = String(localized: "🎬 Training started")
            }
        } else {
            status = String(localized: "🎬 Training started")
        }
        save(session.id)
        if !fromWatch && !link.sendTraining(start: true) {
            status = String(localized: "Start training on your Watch too, so it can count your strokes")
        }
    }

    func stop(at time: Date = Date(), fromWatch: Bool = false) {
        guard let id = activeID else { return }
        update(id) { $0.end = time }
        activeID = nil
        if !fromWatch { _ = link.sendTraining(start: false) }
        let running = partTask
        partTask?.cancel()
        partTask = nil
        guard filming else {
            status = String(localized: "✅ Training saved")
            return
        }
        if startedRecorder { recorder.stop() }
        savingVideo = true
        finishingFrom = partFrom
        status = String(localized: "Saving the training video…")
        Task {
            // Wordt er net een stuk bewaard? Dat eerst laten afmaken.
            if let next = await running?.value { finishingFrom = next }
            // Even wachten tot het laatste stukje klaar is.
            try? await Task.sleep(for: .seconds(startedRecorder ? 2 : recorder.segmentLength + 2))
            _ = await savePart(id, from: finishingFrom ?? time, until: time)
            finishingFrom = nil
            // Intussen kan er al een nieuwe training lopen: die heeft zijn eigen beelden nog nodig.
            if activeID != nil {
                recorder.keepFootage(from: partFrom)
            } else {
                recorder.keepFootage(from: nil)
                recorder.setPowerSaver(false)
            }
            savingVideo = false
            status = String(localized: "✅ Training saved")
            if TrainingSettings.on("training.photos") { await saveToPhotos(id) }
        }
    }

    // MARK: - Video in stukken

    private func runParts(_ id: String) {
        var from = partFrom
        partTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                if Task.isCancelled { break }
                if Date().timeIntervalSince(from) >= partLength {
                    // In een losse taak, zodat stoppen het bewaren niet halverwege afbreekt.
                    let begin = from
                    from = await Task { await self.savePart(id, from: begin, until: nil) }.value
                    if activeID == id {
                        partFrom = from
                        recorder.keepFootage(from: finishingFrom ?? from)
                    }
                }
            }
            return from
        }
    }

    /// Alles wat er sinds `begin` gefilmd is naar een bestand schrijven (zonder opnieuw te comprimeren).
    /// Geeft terug vanaf waar het volgende stuk begint.
    private func savePart(_ id: String, from begin: Date, until: Date?) async -> Date {
        var from = begin
        for _ in 0..<50 {
            let name = "part-\(UUID().uuidString.prefix(8)).mp4"
            let out = Self.folder(id).appendingPathComponent(name)
            do {
                guard let part = try await recorder.exportPart(from: from, to: until, output: out) else { break }
                update(id) { $0.parts.append(VideoPart(file: name, start: part.start, duration: part.duration)) }
                from = part.next
            } catch {
                try? FileManager.default.removeItem(at: out)
                status = String(localized: "⚠️ Saving video failed: \(error.localizedDescription)")
                break
            }
        }
        return from
    }

    // MARK: - Van de Watch

    /// Berichten van de Watch die met "train" beginnen. Kan ook later binnenkomen, uit de wachtrij.
    func receive(_ msg: [String: Any], type: String, time: Date, place: String?) -> String {
        switch type {
        case "trainstart":
            // Een oud bericht uit de wachtrij mag geen nieuwe training beginnen.
            guard Date().timeIntervalSince(time) < 120 else { return "✓" }
            if !isActive { start(at: time, place: place, fromWatch: true) }
            return filming ? String(localized: "🎬 iPhone filming") : String(localized: "🎬 Training started")
        case "trainstop":
            // Alleen de training die toen liep.
            if let active, active.start <= time { stop(at: time, fromWatch: true) }
            return String(localized: "✅ Training saved")
        case "traindata":
            addData(msg)
            return "✓"
        case "trainmark":
            let good = msg["good"] as? Bool ?? true
            guard let id = sessionID(at: time) else { return "?" }
            update(id) { $0.marks.append(MarkRecord(time: time, good: good)) }
            return good ? String(localized: "👍 Marked") : String(localized: "👎 Marked")
        case "traindrill":
            guard let kind = (msg["kind"] as? String).flatMap(StrokeKind.init(rawValue:)),
                  let id = sessionID(at: time) else { return "?" }
            update(id) { $0.drills.append(DrillRecord(time: time, kind: kind, goal: msg["goal"] as? Int ?? 0,
                                                      done: msg["done"] as? Int ?? 0)) }
            return "✓"
        default:
            return "?"
        }
    }

    /// Bij welke training hoort dit moment? Met wat speling aan het eind voor late berichten.
    private func sessionID(at time: Date) -> String? {
        sessions.last { $0.start.addingTimeInterval(-10) <= time && time <= ($0.end ?? .distantFuture).addingTimeInterval(10) }?.id
    }

    private func addData(_ msg: [String: Any]) {
        let raw = msg["strokes"] as? [[String: Any]] ?? []
        let heart = (msg["hr"] as? [[Double]] ?? []).filter { $0.count == 2 }
        let first = (raw.first?["t"] as? Double) ?? heart.first?[0]
        guard let first, let id = sessionID(at: Date(timeIntervalSince1970: first)) else { return }

        let learn = TrainingSettings.on("training.learn")
        var strokes: [StrokeRecord] = []
        for item in raw {
            guard let t = item["t"] as? Double,
                  let guess = (item["k"] as? String).flatMap(StrokeKind.init(rawValue:)) else { continue }
            let features = item["f"] as? [Double] ?? []
            let drill = (item["d"] as? String).flatMap(StrokeKind.init(rawValue:))
            // Tijdens een oefening weten we welke slag het is; daar leert de herkenning van.
            let kind = drill ?? (learn ? learner.classify(features, guess: guess) : guess)
            if learn, let drill { learner.add(drill, features) }
            strokes.append(StrokeRecord(time: Date(timeIntervalSince1970: t), kind: kind,
                                        peak: item["r"] as? Double ?? 0, impact: item["i"] as? Double ?? 0,
                                        prep: item["p"] as? Double ?? 0, features: features, drill: drill))
        }
        update(id) { s in
            s.strokes.append(contentsOf: strokes)
            s.strokes.sort { $0.time < $1.time }
            s.heart.append(contentsOf: heart.map { HeartSample(time: Date(timeIntervalSince1970: $0[0]), bpm: $0[1]) })
            s.heart.sort { $0.time < $1.time }
            if let kcal = msg["kcal"] as? Double, kcal > (s.kcal ?? 0) { s.kcal = kcal }
            if let meters = msg["meters"] as? Double, meters > (s.meters ?? 0) { s.meters = meters }
        }
        if learn, strokes.contains(where: { $0.drill != nil }) { saveLearner() }
    }

    // MARK: - Aanpassen

    /// Type met de hand verbeteren. De herkenning leert daarvan.
    func correct(_ stroke: StrokeRecord, in id: String, to kind: StrokeKind) {
        update(id) { s in
            guard let i = s.strokes.firstIndex(where: { $0.id == stroke.id }) else { return }
            s.strokes[i].kind = kind
            s.strokes[i].corrected = true
        }
        if TrainingSettings.on("training.learn") {
            learner.add(kind, stroke.features)
            saveLearner()
        }
    }

    func removeStroke(_ stroke: StrokeRecord, in id: String) {
        update(id) { $0.strokes.removeAll { $0.id == stroke.id } }
    }

    func resetLearner() {
        learner = StrokeLearner()
        saveLearner()
    }

    func delete(_ id: String) {
        guard id != activeID else { return }
        if analyzingID == id { cancelAnalysis() }
        sessions.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: Self.folder(id))
    }

    /// Alleen de video weg; cijfers, houding en positie blijven.
    func deleteVideo(_ id: String) {
        guard id != activeID, let s = sessions.first(where: { $0.id == id }) else { return }
        for part in s.parts { try? FileManager.default.removeItem(at: Self.url(part, in: id)) }
        update(id) { $0.parts = [] }
    }

    func videoSize(_ id: String) -> Double {
        guard let s = sessions.first(where: { $0.id == id }) else { return 0 }
        let bytes = s.parts.reduce(0) { sum, part in
            sum + ((try? Self.url(part, in: id).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return Double(bytes) / 1_000_000_000
    }

    // MARK: - Analyse

    func analyze(_ id: String, setup: AnalysisSetup) {
        guard analyzingID == nil, let session = sessions.first(where: { $0.id == id }), !session.parts.isEmpty else { return }
        update(id) { $0.setup = setup }
        analyzingID = id
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        let options = TrainingAnalyzer.Options(posture: TrainingSettings.on("training.posture"),
                                               position: TrainingSettings.on("training.position"),
                                               leftHanded: TrainingSettings.on("training.left"))
        let files = session.parts.map { (part: $0, url: Self.url($0, in: id)) }
        let moments = session.strokes.map { (id: $0.id, time: $0.time) }
        analysisTask = Task {
            let output = await TrainingAnalyzer.run(parts: files, strokes: moments, setup: setup, options: options) { value in
                Task { @MainActor in if self.analyzingID == id { self.progress = value } }
            }
            if !Task.isCancelled {
                update(id) { s in
                    s.analysis = output.result
                    s.coachText = nil
                    for i in s.strokes.indices {
                        if let posture = output.postures[s.strokes[i].id] { s.strokes[i].posture = posture }
                    }
                }
                await writeCoach(id)
            }
            analyzingID = nil
            progress = nil
        }
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
    }

    /// Verslag laten schrijven door het taalmodel op de iPhone, als dat er is.
    func writeCoach(_ id: String) async {
        guard TrainingSettings.on("training.ai"), let s = sessions.first(where: { $0.id == id }) else { return }
        let earlier = sessions.filter { $0.start < s.start && $0.end != nil }
        if let text = await TrainingCoach.report(for: s, earlier: earlier) {
            update(id) { $0.coachText = text }
        }
    }

    // MARK: - Opslaan

    private func update(_ id: String, _ change: (inout TrainingSession) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&sessions[i])
        save(id)
    }

    private func save(_ id: String) {
        guard let s = sessions.first(where: { $0.id == id }), let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: Self.folder(id).appendingPathComponent("session.json"), options: .atomic)
    }

    private func saveLearner() {
        if let data = try? JSONEncoder().encode(learner) { try? data.write(to: Self.learnerFile, options: .atomic) }
    }

    private func load() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: Self.learnerFile),
           let saved = try? decoder.decode(StrokeLearner.self, from: data) { learner = saved }
        let folders = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        sessions = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")) else { return nil }
            return try? decoder.decode(TrainingSession.self, from: data)
        }.sorted { $0.start < $1.start }
        // App gestopt tijdens een training: afsluiten bij het laatste wat we hebben.
        for i in sessions.indices where sessions[i].end == nil {
            let last = [sessions[i].parts.last?.end, sessions[i].strokes.last?.time, sessions[i].heart.last?.time]
                .compactMap { $0 }.max()
            sessions[i].end = last ?? sessions[i].start
            save(sessions[i].id)
        }
    }

    /// Oude video's opruimen, alleen als dat aanstaat.
    private func cleanup() {
        guard TrainingSettings.on("training.cleanup") else { return }
        let limit = Date().addingTimeInterval(-Double(TrainingSettings.int("training.cleanupdays")) * 86400)
        for s in sessions where s.start < limit && !s.parts.isEmpty { deleteVideo(s.id) }
    }

    func saveToPhotos(_ id: String) async {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else {
            status = String(localized: "No access to Photos. Turn it on in Settings › Ventana.")
            return
        }
        for part in s.parts {
            let url = Self.url(part, in: id)
            try? await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        }
        status = String(localized: "✅ Saved to Photos")
    }
}

// MARK: - Afspelen

/// Plakt momenten uit een training aan elkaar om af te spelen of te delen, zonder eerst bestanden te maken.
enum TrainingVideo {
    static func composition(_ session: TrainingSession, ranges: [(Date, Date)]) async -> AVMutableComposition? {
        let comp = AVMutableComposition()
        guard let video = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        let audio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var transform: CGAffineTransform?
        var cache: [String: (AVURLAsset, AVAssetTrack, AVAssetTrack?, Double)] = [:]

        for (from, to) in ranges {
            for part in session.parts where part.end > from && part.start < to {
                if cache[part.file] == nil {
                    let asset = AVURLAsset(url: TrainingModel.url(part, in: session.id))
                    guard let v = try? await asset.loadTracks(withMediaType: .video).first,
                          let length = try? await asset.load(.duration).seconds else { continue }
                    let a = try? await asset.loadTracks(withMediaType: .audio).first
                    cache[part.file] = (asset, v, a, length)
                    if transform == nil { transform = try? await v.load(.preferredTransform) }
                }
                guard let entry = cache[part.file] else { continue }
                let lo = max(0, from.timeIntervalSince(part.start))
                let hi = min(entry.3, to.timeIntervalSince(part.start))
                guard hi - lo > 0.05 else { continue }
                let range = CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                                        end: CMTime(seconds: hi, preferredTimescale: 600))
                guard (try? video.insertTimeRange(range, of: entry.1, at: cursor)) != nil else { continue }
                if let audio, let a = entry.2 { try? audio.insertTimeRange(range, of: a, at: cursor) }
                cursor = CMTimeAdd(cursor, range.duration)
            }
        }
        guard cursor.seconds > 0.05 else { return nil }
        video.preferredTransform = transform ?? .identity
        return comp
    }

    /// Rond een slag: 2 seconden ervoor tot 1,5 seconde erna. Overlappende momenten worden één geheel.
    static func ranges(around times: [Date], before: Double = 2, after: Double = 1.5) -> [(Date, Date)] {
        var out: [(Date, Date)] = []
        for t in times.sorted() {
            let from = t.addingTimeInterval(-before), to = t.addingTimeInterval(after)
            if let last = out.last, from <= last.1 { out[out.count - 1].1 = max(last.1, to) } else { out.append((from, to)) }
        }
        return out
    }

    static func export(_ session: TrainingSession, ranges: [(Date, Date)], name: String) async throws -> URL {
        guard let comp = await composition(session, ranges: ranges) else { throw CameraRecorder.ClipError.noFootage }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".mp4")
        try await CameraRecorder.export(comp, preset: AVAssetExportPresetHighestQuality, to: out)
        return out
    }
}
