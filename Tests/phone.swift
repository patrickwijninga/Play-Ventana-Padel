import Foundation
// Test van de iPhone-kant: baanberekening, leren en cijfers. Wordt met TrainingData.swift gecompileerd.
@main struct PhoneTests {
    static func main() {
        var failed = 0
        func check(_ name: String, _ ok: Bool) { print((ok ? "ok   " : "FOUT ") + name); if !ok { failed += 1 } }

        let corners = [(0.35, 0.4), (0.65, 0.4), (0.9, 0.9), (0.1, 0.9)]
        let h = Homography(from: corners, to: [(0, 0), (10, 0), (10, 10), (0, 10)])!
        for (c, want) in zip(corners, [(0.0, 0.0), (10.0, 0.0), (10.0, 10.0), (0.0, 10.0)]) {
            let p = h.map(c.0, c.1)!
            check("hoek \(want)", abs(p.x - want.0) < 1e-6 && abs(p.y - want.1) < 1e-6)
        }
        // Snijpunt van de diagonalen is ook in perspectief het midden van de baan.
        let m = h.map(0.5, 0.4 + 0.5 * 0.3 / 1.1)!
        check("midden", abs(m.x - 5) < 1e-6 && abs(m.y - 5) < 1e-6)
        check("vier punten op een lijn", Homography(from: [(0, 0), (1, 1), (2, 2), (3, 3)], to: [(0, 0), (1, 0), (1, 1), (0, 1)]) == nil)

        var l = StrokeLearner()
        let fh = [14, 0.8, 0.1, 3, 0.3, 0.2], bj = [12, 0.7, 0.3, 3, 0.3, 0.2]
        check("leert nog niets", l.classify(bj, guess: .forehand) == .forehand)
        for i in 0..<8 { l.add(.forehand, fh.map { $0 + Double(i % 3) * 0.02 }); l.add(.bandeja, bj.map { $0 + Double(i % 3) * 0.02 }) }
        check("lage bandeja geleerd", l.classify(bj, guess: .forehand) == .bandeja)
        check("onbekend type blijft staan", l.classify(bj, guess: .backhand) == .backhand)
        for _ in 0..<100 { l.add(.forehand, fh) }
        check("hooguit 60 voorbeelden", l.count(.forehand) == 60)

        var s = TrainingSession(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 3600))
        for i in 0..<90 {
            s.strokes.append(StrokeRecord(time: Date(timeIntervalSince1970: Double(i) * 30), kind: i % 2 == 0 ? .forehand : .smash,
                                          peak: (i % 2 == 0 ? 10 : 20) * (i < 60 ? 1 : 0.8), impact: 3, prep: 0.4, features: []))
        }
        let st = TrainingStats(s)
        check("tellen", st.total == 90 && st.count(.smash) == 45)
        check("vermoeidheid", st.fade.map { abs($0 + 0.2) < 0.01 } ?? false)
        check("geen positie zonder analyse", st.zones == nil)
        let copy = try! JSONDecoder().decode(TrainingSession.self, from: JSONEncoder().encode(s))
        check("opslaan en lezen", copy.strokes.count == 90)
        print(failed == 0 ? "Alles goed" : "\(failed) fout")
        exit(failed == 0 ? 0 : 1)
    }
}
