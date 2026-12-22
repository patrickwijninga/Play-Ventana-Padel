import Foundation
import Combine
import WatchConnectivity

/// De stand zoals de Watch hem doorgeeft (sets, games, punten, wie serveert).
struct Board: Codable, Equatable {
    var sets: [[Int]] = []
    var games: [Int] = [0, 0]
    var pts: [String] = ["0", "0"]
    var tb = false
    var star = false
    var winner: Int? = nil
    var server: Int? = nil

    init() {}

    init?(_ dict: Any?) {
        guard let d = dict as? [String: Any] else { return nil }
        sets = d["sets"] as? [[Int]] ?? []
        games = d["games"] as? [Int] ?? [0, 0]
        pts = d["pts"] as? [String] ?? ["0", "0"]
        tb = d["tb"] as? Bool ?? false
        star = d["star"] as? Bool ?? false
        winner = d["winner"] as? Int
        server = d["server"] as? Int
        guard games.count == 2, pts.count == 2 else { return nil }
    }

    /// Kort, bv. "6-4 3-6 7-5".
    var setsLine: String {
        (sets + (winner == nil && games != [0, 0] ? [games] : [])).map { "\($0[0])-\($0[1])" }.joined(separator: " ")
    }
}

/// Wat een punt vooraf betekende: kon een team er een game, set of de wedstrijd mee winnen?
struct PointOutlook: Codable, Equatable {
    var game: [Bool]
    var set: [Bool]
    var match: [Bool]

    init?(_ dict: Any?) {
        guard let d = dict as? [String: Any],
              let game = d["game"] as? [Bool], let set = d["set"] as? [Bool], let match = d["match"] as? [Bool],
              game.count == 2, set.count == 2, match.count == 2 else { return nil }
        self.game = game
        self.set = set
        self.match = match
    }
}

/// Eén gebeurtenis van de Watch (of doorgegeven door de master).
struct WatchEvent {
    let type: String
    let time: Date
    let id: String?
    var team: Int? = nil
    var server: Int? = nil
    var pre: PointOutlook? = nil
    var board: Board? = nil
}

/// Ontvangt punten en highlights van de Watch.
final class WatchLink: NSObject, ObservableObject, WCSessionDelegate {
    @Published var score = String(localized: "No score yet")
    @Published var board: Board?
    @Published var watchConnected = false

    /// Gebeurtenis -> statustekst die terug naar de Watch gaat
    var onEvent: (@MainActor (WatchEvent) -> String)?
    /// Berichten voor de training (type begint met "train"): bericht, type en tijd.
    var onTraining: (@MainActor ([String: Any], String, Date) -> String)?

    // Al verwerkte bericht-id's (alleen op de main thread), met het antwoord dat we toen gaven.
    private var seen: [String: String] = [:]
    private var seenOrder: [String] = []

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    @MainActor
    private func handle(_ msg: [String: Any]) -> String {
        // Dubbel aangekomen? (sendMessage gaf een fout terwijl het bericht wél aankwam,
        // en de Watch zette het daarna ook nog in de wachtrij.) Dan niets opnieuw doen.
        let id = msg["id"] as? String
        if let id, let previous = seen[id] { return previous }

        if let s = msg["score"] as? String { score = s }
        let parsed = Board(msg["board"])
        if let parsed { board = parsed }
        guard let type = msg["type"] as? String else { return "?" }
        let time = (msg["t"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        let reply: String
        if type.hasPrefix("train") {
            reply = onTraining?(msg, type, time) ?? "✓"
        } else {
            let event = WatchEvent(type: type, time: time, id: id,
                                   team: msg["team"] as? Int, server: msg["server"] as? Int,
                                   pre: PointOutlook(msg["pre"]), board: parsed)
            reply = onEvent?(event) ?? "✓"
        }

        if let id {
            seen[id] = reply
            seenOrder.append(id)
            if seenOrder.count > 500 {
                seen[seenOrder.removeFirst()] = nil
            }
        }
        return reply
    }

    /// Stuurt de uitslag van een ⭐ naar de Watch (clip klaar of mislukt).
    func sendResult(_ text: String, ok: Bool) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let msg: [String: Any] = ["result": text, "ok": ok]
        if session.isReachable {
            session.sendMessage(msg, replyHandler: nil, errorHandler: { _ in
                session.transferUserInfo(msg)
            })
        } else {
            session.transferUserInfo(msg)
        }
    }

    /// Spelersnamen naar de Watch. Als "applicationContext": de Watch krijgt altijd de laatste versie,
    /// ook als de Watch-app op dat moment dicht is.
    func sendNames(_ names: [String]) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(["names": names, "training": TrainingSettings.watchConfig])
    }

    /// Training op de Watch starten of stoppen. Geeft false als de Watch-app nu niet bereikbaar is.
    func sendTraining(start: Bool) -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return false }
        session.sendMessage(["trainingCommand": start ? "start" : "stop"], replyHandler: nil, errorHandler: nil)
        return true
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async {
            let status = MainActor.assumeIsolated { self.handle(message) }
            replyHandler(["status": status])
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        DispatchQueue.main.async {
            _ = MainActor.assumeIsolated { self.handle(message) }
        }
    }

    // Berichten die in de wachtrij stonden (Watch was even buiten bereik)
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        DispatchQueue.main.async {
            _ = MainActor.assumeIsolated { self.handle(userInfo) }
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        update(session)
        // Namen die eerder niet weg konden (sessie nog niet actief): nu alsnog sturen.
        let d = UserDefaults.standard
        sendNames([d.string(forKey: "ventana.names.us") ?? "", d.string(forKey: "ventana.names.them") ?? ""])
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        update(session)
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    private func update(_ session: WCSession) {
        let ok = session.activationState == .activated && session.isPaired && session.isReachable
        DispatchQueue.main.async { self.watchConnected = ok }
    }
}
