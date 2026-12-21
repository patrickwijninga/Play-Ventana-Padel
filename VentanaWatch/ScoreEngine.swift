import Foundation
import Combine

/// Wat er gebeurt bij 40-40.
enum DeuceMode: String, Codable, CaseIterable {
    case advantage      // klassiek voordeel, onbeperkt
    case starPoint      // FIP 2026: hooguit twee keer voordeel, daarna één beslissend Star Point
    case goldenPoint    // meteen één beslissend punt
}

/// Padel-score: 0/15/30/40, voordeel / Star Point / golden point, games, sets (best of 3), tiebreak bij 6-6.
struct ScoreState: Equatable, Codable {
    var points = [0, 0]          // 0..3 = 0/15/30/40, 4 = AD (alleen zonder golden point). In tiebreak: gewone telling.
    var games = [0, 0]
    var sets: [[Int]] = []       // afgeronde sets, bv. [[6,4],[3,6]]
    var tiebreak = false
    var winner: Int? = nil       // 0 = wij, 1 = zij
    var deuceCount: Int? = nil   // hoe vaak het in deze game 40-40 werd (optioneel, voor oude opgeslagen standen)
    var starPoint: Bool? = nil   // true = het volgende punt is het Star Point
    var server: Int? = nil       // wie deze game serveert (0 = wij, 1 = zij); nil = niet bijgehouden
    var tbFirst: Int? = nil      // wie in de tiebreak het eerste punt serveerde

    var isStarPoint: Bool { starPoint == true }

    var setsWon: [Int] {
        var won = [0, 0]
        for s in sets { won[s[0] > s[1] ? 0 : 1] += 1 }
        return won
    }

    /// Wie het volgende punt serveert. In de tiebreak: eerst één punt, daarna om de twee punten wisselen.
    var currentServer: Int? {
        guard let server else { return nil }
        guard tiebreak, let first = tbFirst else { return server }
        let played = points[0] + points[1]
        return ((played + 1) / 2) % 2 == 0 ? first : 1 - first
    }

    /// Wat het volgende punt voor elk team zou betekenen: game, set of wedstrijd.
    func outlook(mode: DeuceMode) -> (game: [Bool], set: [Bool], match: [Bool]) {
        var game = [false, false], set = [false, false], match = [false, false]
        guard winner == nil else { return (game, set, match) }
        for t in 0...1 {
            var next = self
            next.addPoint(t, mode: mode)
            set[t] = next.sets.count > sets.count
            game[t] = set[t] || next.games != games
            match[t] = next.winner == t
        }
        return (game, set, match)
    }

    /// De stand als losse velden, voor de iPhone (scorebord in de video, statistieken).
    var board: [String: Any] {
        var b: [String: Any] = [
            "sets": sets,
            "games": games,
            "pts": [pointLabel(0), pointLabel(1)],
            "tb": tiebreak,
            "star": isStarPoint,
        ]
        if let w = winner { b["winner"] = w }
        if let s = currentServer { b["server"] = s }
        return b
    }

    func pointLabel(_ t: Int) -> String {
        if tiebreak { return "\(points[t])" }
        let o = 1 - t
        if points[t] == 4 { return "AD" }
        if points[o] == 4 { return "40" }
        return ["0", "15", "30", "40"][min(points[t], 3)]
    }

    /// Korte regel voor het iPhone-scherm, bv. "6-4  2-1  |  30-15"
    var summary: String {
        let done = sets.map { "\($0[0])-\($0[1])" }
        if let w = winner {
            return done.joined(separator: "  ") + "  " + (w == 0 ? String(localized: "🏆 Us") : String(localized: "🏆 Them"))
        }
        let parts = done + ["\(games[0])-\(games[1])"]
        return parts.joined(separator: "  ") + "  |  " + pointLabel(0) + "-" + pointLabel(1)
            + (tiebreak ? " TB" : "") + (isStarPoint ? " ★" : "")
    }

    mutating func addPoint(_ t: Int, mode: DeuceMode) {
        guard winner == nil else { return }
        let o = 1 - t
        if tiebreak {
            points[t] += 1
            if points[t] >= 7 && points[t] - points[o] >= 2 { winGame(t) }
            return
        }
        let pt = points[t], po = points[o]
        if pt == 4 {
            winGame(t)                       // voordeel benut
        } else if po == 4 {
            points[o] = 3                    // voordeel verloren: terug naar 40-40
            deuceCount = (deuceCount ?? 1) + 1
        } else if pt == 3 && po == 3 {
            // 40-40: beslissend punt bij golden point, of bij het Star Point (derde keer 40-40)
            if mode == .goldenPoint || (mode == .starPoint && (deuceCount ?? 1) >= 3) {
                winGame(t)
            } else {
                points[t] = 4
            }
        } else if pt == 3 {
            winGame(t)
        } else {
            points[t] += 1
            if points == [3, 3] { deuceCount = 1 }
        }
        if winner == nil {
            starPoint = (mode == .starPoint && points == [3, 3] && (deuceCount ?? 0) >= 3) ? true : nil
        }
    }

    private mutating func winGame(_ t: Int) {
        let o = 1 - t
        let wasTiebreak = tiebreak
        points = [0, 0]
        deuceCount = nil
        starPoint = nil
        games[t] += 1
        if tiebreak || (games[t] >= 6 && games[t] - games[o] >= 2) {
            sets.append(games)
            games = [0, 0]
            tiebreak = false
            if setsWon[t] == 2 { winner = t }
        } else if games[0] == 6 && games[1] == 6 {
            tiebreak = true
        }
        // Serve: elke game wisselt het andere team. Na een tiebreak begint het team
        // dat de tiebreak níet opende met serveren.
        if let s = server {
            server = wasTiebreak ? 1 - (tbFirst ?? s) : 1 - s
        }
        tbFirst = tiebreak ? server : nil
    }
}

/// Houdt de score bij en bewaart hem op de Watch, zodat een herstart van de app de stand niet kwijtraakt.
final class ScoreEngine: ObservableObject {
    @Published private(set) var state = ScoreState() { didSet { save() } }
    @Published var deuceMode: DeuceMode = .starPoint { didSet { save() } }
    private var history: [ScoreState] = [] { didSet { save() } }

    private struct Saved: Codable {
        var state: ScoreState
        var history: [ScoreState]
        var goldenPoint: Bool? = nil      // oude versie
        var deuceMode: DeuceMode? = nil
    }
    private let key = "ventana.score"
    private var loading = false

    init() {
        loading = true
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            state = saved.state
            history = saved.history
            deuceMode = saved.deuceMode ?? ((saved.goldenPoint ?? true) ? .goldenPoint : .advantage)
        }
        loading = false
    }

    private func save() {
        guard !loading else { return }
        let saved = Saved(state: state, history: Array(history.suffix(300)), deuceMode: deuceMode)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    var canUndo: Bool { !history.isEmpty }

    func point(_ t: Int) {
        guard state.winner == nil else { return }
        history.append(state)
        state.addPoint(t, mode: deuceMode)
    }

    func undo() {
        if let last = history.popLast() { state = last }
    }

    /// Nieuwe wedstrijd. `server`: wie als eerste serveert (nil = niet bijhouden).
    func reset(server: Int? = nil) {
        history.removeAll()
        var fresh = ScoreState()
        fresh.server = server
        state = fresh
    }

    /// Serve handmatig omzetten (als het een keer verkeerd staat). Kan met ↩︎ terug.
    func switchServer() {
        guard state.server != nil else { return }
        history.append(state)
        if state.tiebreak, let first = state.tbFirst {
            state.tbFirst = 1 - first
        } else if let s = state.server {
            state.server = 1 - s
        }
    }
}
