import Foundation
import Combine
import Photos
import EventKit

/// Een VAR-clip die klaar is om terug te kijken.
struct Replay: Identifiable {
    let id = UUID()
    let url: URL
}

/// Wat we bij een bewaarde clip onthouden: bij welke wedstrijd hij hoort en of het een lange rally was.
struct ClipInfo: Codable {
    var match: String?
    var long: Bool
    var auto: Bool
}

/// Eén punt van een wedstrijd.
struct PointRecord: Codable {
    var time: Date
    var team: Int
    var server: Int?
    var pre: PointOutlook?
}

/// Eén wedstrijd: wanneer, wie, de punten en de laatste stand.
struct MatchRecord: Codable, Identifiable {
    var id: String
    var start: Date
    var end: Date?
    var names: [String]
    var board: Board?
    var points: [PointRecord] = []
    /// Uit de agenda: waar en wanneer (bv. "Peakz Padel · Atoomweg · Baan 6"), en wie er meespeelden.
    var place: String? = nil
    var players: [String]? = nil

    var lastActivity: Date { end ?? points.last?.time ?? start }
}

/// Camera-kant: houdt bij wanneer punten vielen, knipt rally's (⭐) en VAR-clips,
/// bewaart wedstrijden met statistieken, en praat met de iPad (master) als die er is.
@MainActor
final class MatchModel: ObservableObject {
    let recorder = CameraRecorder()
    let link = WatchLink()
    let peers = PeerLink(role: .camera)
    let bookings = BookingFinder()
    let training: TrainingModel

    @Published var clips: [URL] = []
    @Published var status = ""
    @Published var replay: Replay?
    @Published private(set) var matches: [MatchRecord] = []
    @Published private(set) var clipInfo: [String: ClipInfo] = [:]

    private var pointTimes: [Date] = []
    /// Welke stand er op welk moment was, voor het scorebord in de clip.
    private var scoreLog: [(time: Date, board: Board)] = []
    private var currentMatchID: String?
    private var seenIDs: Set<String> = []
    private var bag: Set<AnyCancellable> = []
    private var statusTimer: Timer?

    // Instellingen voor het knippen (seconden)
    private let maxClip: TimeInterval = 45      // nooit langer dan dit
    private let minClip: TimeInterval = 8       // nooit korter dan dit
    private let fallback: TimeInterval = 20     // als er nog geen vorig punt is
    private let preRoll: TimeInterval = 1       // iets eerder beginnen
    private let postRoll: TimeInterval = 2      // iets later stoppen
    private let recentPoint: TimeInterval = 12  // ⭐ binnen zoveel sec na een punt = die rally
    private let varLength: TimeInterval = 12    // zoveel seconden terug bij VAR

    // Instellingen uit het instellingenscherm
    private var defaults: UserDefaults { .standard }
    private var autoLong: Bool { defaults.object(forKey: "ventana.long.auto") as? Bool ?? true }
    private var longSeconds: TimeInterval { TimeInterval(defaults.object(forKey: "ventana.long.seconds") as? Int ?? 40) }
    var names: [String] {
        [defaults.string(forKey: "ventana.names.us") ?? "", defaults.string(forKey: "ventana.names.them") ?? ""]
    }
    /// Hele wedstrijd filmen (Instellingen › Hele wedstrijd).
    var fullMatch: Bool { defaults.bool(forKey: "ventana.fullmatch") }

    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let matchesFile = docs.appendingPathComponent("matches.json")
    private static let clipInfoFile = CameraRecorder.clipsDir.appendingPathComponent("clips.json")
    static let reelsDir: URL = {
        let dir = docs.appendingPathComponent("Reels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init() {
        TrainingSettings.register()
        training = TrainingModel(recorder: recorder, link: link)
        let files = (try? FileManager.default.contentsOfDirectory(at: CameraRecorder.clipsDir,
                                                                  includingPropertiesForKeys: nil)) ?? []
        clips = files.filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        loadStore()

        // Van de Watch: zelf verwerken en doorgeven aan de master.
        link.onEvent = { [weak self] event in
            guard let self else { return "?" }
            let eventID = event.id ?? UUID().uuidString
            let reply = self.handle(event, id: eventID)
            self.peers.send(.init(kind: "event", type: event.type, time: event.time.timeIntervalSince1970,
                                  id: eventID, score: self.link.score,
                                  team: event.team, server: event.server, pre: event.pre, board: event.board))
            return reply
        }

        link.onTraining = { [weak self] msg, type, time in
            guard let self else { return "?" }
            if type == "trainstart" { self.bookings.refresh() }
            return self.training.receive(msg, type: type, time: time, place: self.bookings.booking?.place)
        }

        // Van de master: opdrachten, of Watch-gebeurtenissen van de andere camera.
        peers.onMessage = { [weak self] message, _ in
            self?.handlePeer(message)
        }

        // Status naar de master sturen bij elke verandering, en elke paar seconden.
        recorder.objectWillChange
            .merge(with: link.objectWillChange)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.sendStatus() } }
            .store(in: &bag)
        peers.$peers
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.sendStatus() } }
            .store(in: &bag)
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendStatus() }
        }
    }

    func shutdown() {
        statusTimer?.invalidate()
        training.stop()
        recorder.shutdown()
        peers.stop()
    }

    func toggleRecording() {
        // Tijdens een training is stoppen met filmen hetzelfde als de training stoppen.
        if training.isActive, recorder.isRecording { training.stop(); return }
        recorder.isRecording ? recorder.stop() : recorder.start()
    }

    /// Namen naar de Watch sturen (bij openen en na elke wijziging in de instellingen).
    func sendNames() {
        link.sendNames(names)
    }

    // MARK: - Gebeurtenissen

    private func handle(_ event: WatchEvent, id: String) -> String {
        // Dezelfde gebeurtenis kan via twee wegen binnenkomen (Watch en master): één keer verwerken.
        guard seenIDs.insert(id).inserted else { return "✓" }
        let time = event.time
        if let board = event.board { logScore(board, at: time) }

        switch event.type {
        case "point":
            let previous = pointTimes.last { $0 < time }
            pointTimes.append(time)
            pointTimes.sort()
            recordPoint(event)
            // Lange rally: vanzelf bewaren, net alsof je direct na het punt op ⭐ tikte.
            if autoLong, recorder.isRecording, let previous, time.timeIntervalSince(previous) >= longSeconds {
                _ = highlight(at: time.addingTimeInterval(0.1), id: "long-\(id)", auto: true)
                return String(localized: "✓ Point · long rally saved")
            }
            return recorder.isRecording ? String(localized: "✓ Point") : String(localized: "✓ Point (iPhone isn't filming)")
        case "undo":
            if !pointTimes.isEmpty { pointTimes.removeLast() }
            undoPoint(event)
            return String(localized: "↩︎ Undone")
        case "reset":
            pointTimes.removeAll()
            startMatch(at: time, board: event.board)
            // Nieuwe wedstrijd op de Watch: de iPhone begint meteen met filmen.
            // Loopt de opname al, dan gaat hij gewoon door.
            if !recorder.isRecording { recorder.start() }
            status = String(localized: "🎬 New match · iPhone filming")
            return status
        case "serve":
            updateBoard(event.board)
            return "✓"
        case "highlight":
            return highlight(at: time, id: id)
        case "var":
            return videoReview(at: time, id: id)
        default:
            return "?"
        }
    }

    private func handlePeer(_ message: PeerLink.Message) {
        let time = message.time.map { Date(timeIntervalSince1970: $0) } ?? Date()
        let id = message.id ?? UUID().uuidString
        switch (message.kind, message.type) {
        case ("event", let type?):
            if let score = message.score { link.score = score }
            if let board = message.board { link.board = board }
            let event = WatchEvent(type: type, time: time, id: id, team: message.team,
                                   server: message.server, pre: message.pre, board: message.board)
            _ = handle(event, id: id)
        case ("cmd", "start"?):
            if !recorder.isRecording { recorder.start() }
        case ("cmd", "stop"?):
            if recorder.isRecording { recorder.stop() }
        case ("cmd", "highlight"?):
            _ = handle(WatchEvent(type: "highlight", time: time, id: id), id: id)
        case ("cmd", "var"?):
            _ = handle(WatchEvent(type: "var", time: time, id: id), id: id)
        default:
            break
        }
    }

    private func sendStatus() {
        guard peers.isConnected else { return }
        peers.send(.init(kind: "status", recording: recorder.isRecording, interrupted: recorder.interrupted,
                         info: recorder.message.isEmpty ? status : recorder.message,
                         clips: clips.count, watch: link.watchConnected))
    }

    /// ⭐ of VAR vanaf het scherm van deze iPhone: zelf uitvoeren en de master (en dus de andere camera) laten meedoen.
    func trigger(_ type: String) {
        let id = UUID().uuidString
        let now = Date()
        _ = handle(WatchEvent(type: type, time: now, id: id), id: id)
        peers.send(.init(kind: "event", type: type, time: now.timeIntervalSince1970, id: id, score: link.score))
    }

    // MARK: - Wedstrijden

    private func startMatch(at time: Date, board: Board?) {
        // Lege wedstrijd (geen punten) gewoon vervangen.
        if let id = currentMatchID, let i = matches.firstIndex(where: { $0.id == id }) {
            if matches[i].points.isEmpty {
                matches.remove(at: i)
            } else if matches[i].end == nil {
                matches[i].end = matches[i].points.last?.time
            }
        }
        var match = MatchRecord(id: UUID().uuidString, start: time, names: names, board: board)
        bookings.refresh()
        if let booking = bookings.booking {
            match.place = booking.place
            match.players = booking.players.isEmpty ? nil : booking.players
        }
        matches.append(match)
        currentMatchID = match.id
        saveMatches()
        PlayerStore.shared.recordMatch(at: time)

        // Hele wedstrijd: alles vanaf nu bewaren. Beelden van de vorige wedstrijd gaan dan weg.
        if training.isActive {
            // Een oefenwedstrijd tijdens de training: de training bewaart de beelden al.
        } else if fullMatch {
            recorder.keepFootage(from: time.addingTimeInterval(-5))
            if let free = CameraRecorder.freeSpaceGB(), free < 12 {
                let minutes = Int(free / 10 * 60)
                status = String(localized: "⚠️ Only \(Int(free)) GB free: room for about \(minutes) min of the whole match")
            }
        } else {
            recorder.keepFootage(from: nil)
        }
    }

    private func recordPoint(_ event: WatchEvent) {
        guard let team = event.team else { return }
        if currentMatchID == nil || !matches.contains(where: { $0.id == currentMatchID }) {
            // Punten zonder "Start wedstrijd" (bv. oude Watch-versie): toch een wedstrijd beginnen.
            startMatch(at: event.time, board: nil)
        }
        guard let i = matches.firstIndex(where: { $0.id == currentMatchID }) else { return }
        matches[i].points.append(PointRecord(time: event.time, team: team, server: event.server, pre: event.pre))
        if let board = event.board {
            matches[i].board = board
            matches[i].end = board.winner != nil ? event.time : nil
        }
        saveMatches()
    }

    private func undoPoint(_ event: WatchEvent) {
        guard let i = matches.firstIndex(where: { $0.id == currentMatchID }) else { return }
        if !matches[i].points.isEmpty { matches[i].points.removeLast() }
        if let board = event.board {
            matches[i].board = board
            if board.winner == nil { matches[i].end = nil }
        }
        saveMatches()
    }

    private func updateBoard(_ board: Board?) {
        guard let board, let i = matches.firstIndex(where: { $0.id == currentMatchID }) else { return }
        matches[i].board = board
        saveMatches()
    }

    /// Alle wedstrijden als CSV (voor Numbers of Excel): datum, plaats, teams, uitslag, punten.
    func exportCSV() -> URL? {
        let played = matches.filter { !$0.points.isEmpty }
        guard !played.isEmpty else { return nil }
        func field(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate, .withSpaceBetweenDateAndTime]
        var lines = ["date;place;us;them;result;sets;points_us;points_them;minutes"]
        for m in played {
            let us = m.points.filter { $0.team == 0 }.count
            let them = m.points.count - us
            let result = m.board?.winner == 0 ? "won" : m.board?.winner == 1 ? "lost" : "unfinished"
            let minutes = MatchStats(m).duration.map { String(Int($0 / 60)) } ?? ""
            lines.append([formatter.string(from: m.start), field(m.place ?? ""), field(m.names.first ?? ""),
                          field(m.names.count > 1 ? m.names[1] : ""), result, field(m.board?.setsLine ?? ""),
                          String(us), String(them), minutes].joined(separator: ";"))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Ventana wedstrijden.csv")
        guard (try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        return url
    }

    func deleteMatch(_ match: MatchRecord) {
        matches.removeAll { $0.id == match.id }
        if currentMatchID == match.id { currentMatchID = nil }
        saveMatches()
    }

    /// De clips die bij een wedstrijd horen, op volgorde.
    func clips(for match: MatchRecord) -> [URL] {
        clips.filter { clipInfo[$0.lastPathComponent]?.match == match.id }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func isLong(_ url: URL) -> Bool { clipInfo[url.lastPathComponent]?.long ?? false }

    // MARK: - Opslaan

    private func loadStore() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: Self.matchesFile),
           let list = try? decoder.decode([MatchRecord].self, from: data) {
            matches = list
            // Een wedstrijd van de afgelopen 3 uur zonder einde loopt nog (bv. na een herstart van de app).
            if let last = list.last, last.end == nil, Date().timeIntervalSince(last.lastActivity) < 3 * 3600 {
                currentMatchID = last.id
            }
        }
        if let data = try? Data(contentsOf: Self.clipInfoFile),
           let info = try? decoder.decode([String: ClipInfo].self, from: data) {
            clipInfo = info
        }
    }

    private func saveMatches() {
        if matches.count > 200 { matches.removeFirst(matches.count - 200) }
        if let data = try? JSONEncoder().encode(matches) {
            try? data.write(to: Self.matchesFile, options: .atomic)
        }
    }

    private func saveClipInfo() {
        let existing = Set(clips.map(\.lastPathComponent))
        clipInfo = clipInfo.filter { existing.contains($0.key) }
        if let data = try? JSONEncoder().encode(clipInfo) {
            try? data.write(to: Self.clipInfoFile, options: .atomic)
        }
    }

    // MARK: - ⭐ Rally bewaren

    /// Bepaalt de rally:
    /// - ⭐ kort na een punt  → van het punt daarvoor tot dat punt
    /// - ⭐ tijdens/na een rally zonder punt → van het laatste punt tot nu
    /// `auto`: vanzelf bewaard omdat het een lange rally was.
    @discardableResult
    func highlight(at time: Date = Date(), id: String = UUID().uuidString, auto: Bool = false) -> String {
        // Na Stop kan een ⭐ uit de wachtrij nog binnenkomen; zolang dat moment in de buffer zit, knippen we hem toch.
        guard recorder.isRecording || recorder.hasFootage(at: time) else {
            if !auto { status = String(localized: "Start recording first") }
            return String(localized: "⚠️ iPhone isn't filming")
        }
        let before = pointTimes.filter { $0 <= time }
        var from: Date
        var to: Date
        var gap: TimeInterval?           // tijd tussen de twee punten van deze rally
        if let last = before.last, time.timeIntervalSince(last) < recentPoint {
            to = last.addingTimeInterval(postRoll)
            let previous = before.dropLast().last
            from = previous ?? last.addingTimeInterval(-fallback)
            gap = previous.map { last.timeIntervalSince($0) }
        } else {
            to = time.addingTimeInterval(postRoll)
            from = before.last ?? time.addingTimeInterval(-fallback)
            gap = before.last.map { time.timeIntervalSince($0) }
        }
        from = from.addingTimeInterval(-preRoll)
        let length = to.timeIntervalSince(from)
        if length > maxClip { from = to.addingTimeInterval(-maxClip) }
        if length < minClip { from = to.addingTimeInterval(-minClip) }

        let clipFrom = from
        let clipTo = to
        let boards = boardTimeline(from: clipFrom, to: clipTo)
        let clipNames = names
        let isLong = (gap ?? 0) >= longSeconds
        let matchID = currentMatchID
        // Even wachten tot het stukje met het einde van de rally klaar is.
        let wait = max(0, clipTo.timeIntervalSinceNow) + recorder.segmentLength + 1.5
        status = auto ? String(localized: "⏱ Long rally, saving…") : String(localized: "⭐ Saving rally…")

        Task {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            do {
                let (url, isNew) = try await recorder.makeClip(from: clipFrom, to: clipTo,
                                                               boards: boards, names: clipNames, branded: true)
                if !clips.contains(url) { clips.append(url) }
                let key = url.lastPathComponent
                let old = clipInfo[key]
                clipInfo[key] = ClipInfo(match: old?.match ?? matchID, long: isLong || (old?.long ?? false),
                                         auto: auto && (old?.auto ?? true))
                saveClipInfo()
                let seconds = Int(clipTo.timeIntervalSince(clipFrom).rounded())
                let text = auto ? String(localized: "✅ Long rally saved (\(seconds) s)")
                                : String(localized: "✅ Rally saved (\(seconds) s)")
                status = text
                // Bij een vanzelf bewaarde rally niet nog eens op de Watch tikken als hij al bestond.
                if isNew || !auto { link.sendResult(text, ok: true) }
                if peers.isConnected && isNew { peers.sendFile(url, name: "h|\(id)|\(clipFrom.timeIntervalSince1970)") }
                if isNew { await saveToPhotos(url) }
            } catch {
                status = "❌ \(error.localizedDescription)"
                if !auto { link.sendResult("❌ \(error.localizedDescription)", ok: false) }
            }
        }
        // Nog niet "bewaard": de clip wordt pas over een paar seconden geknipt.
        // De echte uitslag gaat daarna apart naar de Watch.
        return String(localized: "⭐ Saving…")
    }

    // MARK: - Stand in beeld

    private func logScore(_ board: Board, at time: Date) {
        scoreLog.append((time: time, board: board))
        scoreLog.sort { $0.time < $1.time }
        if scoreLog.count > 1000 { scoreLog.removeFirst(scoreLog.count - 1000) }
    }

    /// De stand aan het begin van de clip, en elke verandering daarna (seconden vanaf het begin).
    private func boardTimeline(from: Date, to: Date) -> [(TimeInterval, Board)] {
        var out: [(TimeInterval, Board)] = []
        if let start = scoreLog.last(where: { $0.time <= from }) {
            out.append((0, start.board))
        }
        for entry in scoreLog where entry.time > from && entry.time <= to {
            out.append((entry.time.timeIntervalSince(from), entry.board))
        }
        return out
    }

    // MARK: - Hoogtepuntenfilm

    /// Zet alle rally's van een wedstrijd achter elkaar in één video, en bewaart die in Foto's.
    func makeReel(for match: MatchRecord) async throws -> URL {
        let parts = clips(for: match)
        guard !parts.isEmpty else { throw CameraRecorder.ClipError.noFootage }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let out = Self.reelsDir.appendingPathComponent("Highlights \(formatter.string(from: match.start)).mp4")
        try? FileManager.default.removeItem(at: out)
        try await CameraRecorder.makeReel(from: parts, to: out)
        await saveToPhotos(out)
        return out
    }

    // MARK: - Hele wedstrijd

    /// Zijn de beelden van deze wedstrijd er nog (hele wedstrijd aan, en niet gewist door een herstart)?
    func hasFullFootage(_ match: MatchRecord) -> Bool {
        guard let first = match.points.first?.time else { return false }
        return recorder.hasFootage(at: first)
    }

    /// De hele wedstrijd als één video, met het scorebord zoals het op elk moment stond. Gaat ook naar Foto's.
    func exportFullMatch(_ match: MatchRecord) async throws -> URL {
        let from = match.start.addingTimeInterval(-2)
        let to = (match.end ?? match.lastActivity).addingTimeInterval(5)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let out = Self.reelsDir.appendingPathComponent("Match \(formatter.string(from: match.start)).mp4")
        try? FileManager.default.removeItem(at: out)
        let (url, _) = try await recorder.makeClip(from: from, to: to,
                                                   boards: boardTimeline(from: from, to: to),
                                                   names: match.names, branded: true, output: out)
        await saveToPhotos(url)
        return url
    }

    /// YouTube-hoofdstukken bij de hele-wedstrijdvideo: één regel per game, bv. "12:34 Set 1 · 3-2".
    func chapters(for match: MatchRecord) -> String? {
        let from = match.start.addingTimeInterval(-2)
        let timeline = boardTimeline(from: from, to: (match.end ?? match.lastActivity).addingTimeInterval(5))
        guard timeline.count > 1 else { return nil }
        var lines = ["0:00 Start"]
        var previous = timeline[0].1
        for (t, board) in timeline.dropFirst() {
            defer { previous = board }
            if board.sets.count != previous.sets.count, let set = board.sets.last {
                lines.append("\(Self.timestamp(t)) Set \(board.sets.count): \(set[0])-\(set[1])")
            } else if board.games != previous.games {
                lines.append("\(Self.timestamp(t)) Set \(board.sets.count + 1) · \(board.games[0])-\(board.games[1])")
            }
        }
        return lines.count >= 3 ? lines.joined(separator: "\n") : nil
    }

    private static func timestamp(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - VAR

    /// Knipt de laatste seconden voor een VAR-review. Is er een iPad, dan gaat de clip daarheen;
    /// anders verschijnt hij op dit scherm.
    @discardableResult
    func videoReview(at time: Date = Date(), id: String = UUID().uuidString) -> String {
        guard recorder.isRecording else {
            status = String(localized: "Start recording first")
            return String(localized: "⚠️ iPhone isn't filming")
        }
        let to = time.addingTimeInterval(0.5)
        let from = to.addingTimeInterval(-varLength)
        let wait = max(0, to.timeIntervalSinceNow) + recorder.segmentLength + 1.5
        status = String(localized: "📺 VAR loading…")

        Task {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            do {
                let (url, _) = try await recorder.makeClip(from: from, to: to, replay: true)
                if peers.isConnected {
                    peers.sendFile(url, name: "v|\(id)|\(from.timeIntervalSince1970)")
                    status = String(localized: "📺 VAR sent to iPad")
                    link.sendResult(String(localized: "📺 VAR on the iPad"), ok: true)
                } else {
                    status = ""
                    replay = Replay(url: url)
                    link.sendResult(String(localized: "📺 VAR on the iPhone"), ok: true)
                }
            } catch {
                status = "❌ \(error.localizedDescription)"
                link.sendResult("❌ \(error.localizedDescription)", ok: false)
            }
        }
        return String(localized: "📺 VAR loading…")
    }

    func closeReplay() {
        if let url = replay?.url { try? FileManager.default.removeItem(at: url) }
        replay = nil
    }

    // MARK: - Clips

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        clips.removeAll { $0 == url }
        saveClipInfo()
    }

    private func saveToPhotos(_ url: URL) async {
        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}

// MARK: - Statistieken

/// Cijfers van één wedstrijd, uitgerekend uit de punten.
struct MatchStats {
    struct Chance { var won = 0; var total = 0 }

    var pointsWon = [0, 0]
    var breakPoints = [Chance(), Chance()]
    var setPoints = [Chance(), Chance()]
    var matchPoints = [Chance(), Chance()]
    var longestStreak = [0, 0]
    var duration: TimeInterval?
    var averagePoint: TimeInterval?
    var longestPoint: TimeInterval?

    init(_ match: MatchRecord) {
        var streak = (team: -1, count: 0)
        for p in match.points where p.team == 0 || p.team == 1 {
            pointsWon[p.team] += 1
            streak = streak.team == p.team ? (p.team, streak.count + 1) : (p.team, 1)
            longestStreak[p.team] = max(longestStreak[p.team], streak.count)
            guard let pre = p.pre else { continue }
            for t in 0...1 {
                if pre.game[t], let server = p.server, server != t {
                    breakPoints[t].total += 1
                    if p.team == t { breakPoints[t].won += 1 }
                }
                if pre.set[t] {
                    setPoints[t].total += 1
                    if p.team == t { setPoints[t].won += 1 }
                }
                if pre.match[t] {
                    matchPoints[t].total += 1
                    if p.team == t { matchPoints[t].won += 1 }
                }
            }
        }
        // Tijd per punt: van het ene punt tot het volgende (inclusief de pauze ertussen).
        let times = match.points.map(\.time)
        let gaps = zip(times.dropFirst(), times).map { $0.timeIntervalSince($1) }.filter { $0 > 0 && $0 < 600 }
        if !gaps.isEmpty {
            averagePoint = gaps.reduce(0, +) / Double(gaps.count)
            longestPoint = gaps.max()
        }
        if let first = times.first, let last = times.last, last > first {
            duration = last.timeIntervalSince(first)
        }
    }
}

// MARK: - Reservering uit de agenda

/// Een padelafspraak uit de agenda (bv. uit de bevestigingsmail van Peakz of Playtomic).
struct Booking: Equatable {
    var title: String
    var place: String
    var start: Date
    var end: Date
    var players: [String]
}

/// Zoekt in de agenda de padelafspraak van nu (of die zo begint).
@MainActor
final class BookingFinder: ObservableObject {
    @Published private(set) var booking: Booking?
    private let store = EKEventStore()

    var enabled: Bool { UserDefaults.standard.bool(forKey: "ventana.calendar") }
    var hasAccess: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// Vraagt toestemming; geeft true als de app de agenda mag lezen.
    func requestAccess() async -> Bool {
        if hasAccess { return true }
        let ok = (try? await store.requestFullAccessToEvents()) ?? false
        refresh()
        return ok
    }

    func refresh() {
        guard enabled, hasAccess else { booking = nil; return }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-3 * 3600),
                                                 end: now.addingTimeInterval(2 * 3600), calendars: nil)
        let events = store.events(matching: predicate).filter { !$0.isAllDay && Self.isPadel($0) }
        // Liefst de afspraak die nu bezig is, anders de eerstvolgende.
        let current = events.first { $0.startDate.addingTimeInterval(-30 * 60) <= now && $0.endDate >= now }
        let next = events.filter { $0.startDate > now }.min { $0.startDate < $1.startDate }
        guard let event = current ?? next else { booking = nil; return }
        let new = Booking(title: event.title ?? "Padel",
                          place: Self.place(event),
                          start: event.startDate, end: event.endDate,
                          players: Self.players(event))
        if new != booking { booking = new }
    }

    private static let keywords = ["padel", "peakz", "playtomic", "padellers", "pista", "baan", "court"]

    static func isPadel(_ event: EKEvent) -> Bool {
        let text = [event.title, event.location, event.notes].compactMap { $0 }.joined(separator: " ").lowercased()
        return keywords.contains { text.contains($0) }
    }

    /// Locatie uit de afspraak, met de baan erbij als die in de tekst staat.
    static func place(_ event: EKEvent) -> String {
        var parts: [String] = []
        if let location = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
            parts.append(location.components(separatedBy: "\n").first ?? location)
        } else if let title = event.title, !title.isEmpty {
            parts.append(title)
        }
        let text = [event.title, event.notes].compactMap { $0 }.joined(separator: "\n")
        if let court = firstMatch(#"(?i)\b(baan|court|pista)\s*\d+"#, in: text),
           !parts.joined().lowercased().contains(court.lowercased()) {
            parts.append(court)
        }
        return parts.joined(separator: " · ")
    }

    /// Spelers: genodigden van de afspraak, of wat er na "Spelers:" / "Players:" in de notities staat
    /// (tot het volgende label, zoals "Kosten:"). Eén naam per regel of gescheiden door komma's.
    static func players(_ event: EKEvent) -> [String] {
        var names: [String] = (event.attendees ?? []).compactMap { $0.name }.filter { !$0.contains("@") }
        if names.isEmpty, let notes = event.notes,
           let block = firstMatch(#"(?s)(?:[Ss]pelers|[Pp]layers|[Jj]ugadores)\s*:\s*(.*?)(?=\s*\n\s*\n|\s+\p{Lu}\p{Ll}{2,15}\s*:|$)"#,
                                  in: notes, group: 1) {
            names = block.components(separatedBy: CharacterSet(charactersIn: ",;|\n"))
        }
        return names.map { name -> String in
                // "Guest"/"Gast" is een lege plek, ook als het achteraan een regel staat.
                var words = name.split(separator: " ").map(String.init)
                while let last = words.last, ["guest", "gast"].contains(last.lowercased()) { words.removeLast() }
                return words.joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }

    private static func firstMatch(_ pattern: String, in text: String, group: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(m.range(at: group), in: text) else { return nil }
        return String(text[range]).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Spelers en opstelling

/// Eén speler uit de vaste spelerslijst.
struct Player: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// Naam op het scorebord. Leeg = achternaam (of de hele naam als het één woord is).
    var short = ""
    /// Voorkeurskant: 0 = links (revés), 1 = rechts (drive), nil = maakt niet uit.
    var side: Int? = nil
    var played = 0
    var lastPlayed: Date? = nil

    var boardName: String {
        let s = short.trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { return s.uppercased() }
        let words = name.split(separator: " ").map(String.init)
        return (words.count > 1 ? words.dropFirst().joined(separator: " ") : name).uppercased()
    }

    var firstName: String { name.split(separator: " ").first.map(String.init) ?? name }
}

/// Wie er speelt, wie links en rechts staat, en wie met wie. Schrijft de teamnamen ("LINKS / RECHTS")
/// naar de bestaande instellingen, zodat de Watch, het scorebord en de statistieken ze gewoon gebruiken.
@MainActor
final class PlayerStore: ObservableObject {
    static let shared = PlayerStore()

    /// Plekken: 0 = wij links, 1 = wij rechts, 2 = zij links, 3 = zij rechts.
    @Published private(set) var players: [Player] = []
    @Published private(set) var lineup: [UUID?] = [nil, nil, nil, nil]
    /// Wie "ik" ben: blijft bij Wij als je van partner wisselt.
    @Published var me: UUID? { didSet { save() } }
    private var pairs: [String: Int] = [:]

    private struct Saved: Codable {
        var players: [Player]
        var lineup: [UUID?]
        var me: UUID?
        var pairs: [String: Int]
    }
    private let key = "ventana.players"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            players = saved.players
            lineup = saved.lineup.count == 4 ? saved.lineup : [nil, nil, nil, nil]
            me = saved.me
            pairs = saved.pairs
        }
    }

    private func save() {
        let saved = Saved(players: players, lineup: lineup, me: me, pairs: pairs)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Opslaan en de teamnamen bijwerken (de iPhone stuurt ze dan vanzelf naar de Watch).
    private func changed() {
        save()
        UserDefaults.standard.set(teamName(0), forKey: "ventana.names.us")
        UserDefaults.standard.set(teamName(1), forKey: "ventana.names.them")
    }

    func player(_ id: UUID?) -> Player? {
        guard let id else { return nil }
        return players.first { $0.id == id }
    }

    func player(at slot: Int) -> Player? { player(lineup[slot]) }

    /// "WIJNINGA / JANSEN": links eerst. Leeg als er niemand in het team staat.
    func teamName(_ team: Int) -> String {
        [player(at: team * 2), player(at: team * 2 + 1)].compactMap { $0?.boardName }.joined(separator: " / ")
    }

    var isFull: Bool { !lineup.contains(nil) }

    // MARK: Spelers

    /// Nieuwe speler, of de bestaande met dezelfde naam.
    @discardableResult
    func add(name: String) -> Player? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let existing = players.first(where: {
            $0.name.compare(clean, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) { return existing }
        let player = Player(name: clean)
        players.append(player)
        save()
        return player
    }

    func update(_ player: Player) {
        guard let i = players.firstIndex(where: { $0.id == player.id }) else { return }
        players[i] = player
        changed()
    }

    func delete(_ player: Player) {
        players.removeAll { $0.id == player.id }
        lineup = lineup.map { $0 == player.id ? nil : $0 }
        if me == player.id { me = nil }
        changed()
    }

    // MARK: Opstelling

    /// Speler op een plek zetten. Staat hij al op een andere plek, dan ruilen de twee.
    func assign(_ id: UUID?, to slot: Int) {
        if let id, let from = lineup.firstIndex(of: id), from != slot {
            lineup[from] = lineup[slot]
        }
        lineup[slot] = id
        changed()
    }

    /// Links en rechts omdraaien binnen een team.
    func swapSides(_ team: Int) {
        lineup.swapAt(team * 2, team * 2 + 1)
        changed()
    }

    /// Hele opstelling in één keer (bv. uit de agenda). Per team op voorkeurskant gezet.
    func setLineup(_ slots: [UUID?]) {
        guard slots.count == 4 else { return }
        lineup = slots
        for team in 0...1 {
            if let a = lineup[team * 2], let b = lineup[team * 2 + 1] {
                let arranged = arrange(a, b)
                lineup[team * 2] = arranged[0]
                lineup[team * 2 + 1] = arranged[1]
            }
        }
        changed()
    }

    /// Spelers om uit te kiezen voor een plek: eerst wie vaak met de teamgenoot speelt,
    /// dan wie het vaakst en het laatst meespeelde, dan de rest op naam.
    func suggestions(for slot: Int) -> [Player] {
        let mate = player(at: slot % 2 == 0 ? slot + 1 : slot - 1)
        return players.sorted { a, b in
            let pa = mate.map { pairCount(a.id, $0.id) } ?? 0
            let pb = mate.map { pairCount(b.id, $0.id) } ?? 0
            if pa != pb { return pa > pb }
            if a.played != b.played { return a.played > b.played }
            let la = a.lastPlayed ?? .distantPast
            let lb = b.lastPlayed ?? .distantPast
            if la != lb { return la > lb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func pairCount(_ a: UUID, _ b: UUID) -> Int { pairs[Self.pairKey(a, b)] ?? 0 }

    private static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString, b.uuidString].sorted().joined(separator: "|")
    }

    /// Nieuwe wedstrijd begonnen: bijhouden wie er speelde en wie met wie (voor de suggesties).
    func recordMatch(at date: Date) {
        let ids = lineup.compactMap { $0 }
        guard !ids.isEmpty else { return }
        for i in players.indices where ids.contains(players[i].id) {
            players[i].played += 1
            players[i].lastPlayed = date
        }
        for team in 0...1 {
            if let a = lineup[team * 2], let b = lineup[team * 2 + 1] {
                pairs[Self.pairKey(a, b), default: 0] += 1
            }
        }
        save()
    }

    // MARK: Partners wisselen

    /// Met vier spelers zijn er drie indelingen. Dit geeft de volgende, zodat iedereen een keer
    /// met iedereen speelt. "Ik" (of anders wie nu links bij Wij staat) blijft bij Wij.
    func nextLineup() -> [UUID?]? {
        let ids = lineup.compactMap { $0 }
        guard ids.count == 4 else { return nil }
        let anchor = me.flatMap { ids.contains($0) ? $0 : nil } ?? ids[0]
        guard let anchorSlot = lineup.firstIndex(of: anchor),
              let partner = lineup[anchorSlot % 2 == 0 ? anchorSlot + 1 : anchorSlot - 1] else { return nil }
        let others = ids.filter { $0 != anchor }.sorted { $0.uuidString < $1.uuidString }
        let k = others.firstIndex(of: partner) ?? 0
        let newPartner = others[(k + 1) % others.count]
        let opponents = others.filter { $0 != newPartner }
        return arrange(anchor, newPartner) + arrange(opponents[0], opponents[1])
    }

    func rotatePartners() {
        guard let next = nextLineup() else { return }
        lineup = next
        changed()
    }

    /// Bv. "Patrick & Jan – Piet & Klaas".
    func pairingText(_ slots: [UUID?]) -> String {
        func team(_ t: Int) -> String {
            [slots[t * 2], slots[t * 2 + 1]].compactMap { player($0)?.firstName }.joined(separator: " & ")
        }
        return team(0) + " – " + team(1)
    }

    /// Twee spelers links/rechts zetten: eerst op voorkeurskant, anders zoals ze net stonden.
    private func arrange(_ a: UUID, _ b: UUID) -> [UUID?] {
        let pa = player(a)?.side
        let pb = player(b)?.side
        if let pa, pa != pb { return pa == 0 ? [a, b] : [b, a] }
        if let pb, pb != pa { return pb == 1 ? [a, b] : [b, a] }
        let wasA = lineup.firstIndex(of: a).map { $0 % 2 }
        let wasB = lineup.firstIndex(of: b).map { $0 % 2 }
        if wasA == 1 && wasB != 1 { return [b, a] }
        if wasB == 0 && wasA != 0 { return [b, a] }
        return [a, b]
    }
}
