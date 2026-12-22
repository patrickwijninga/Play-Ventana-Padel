#if DEBUG
import SwiftUI

/// Alleen voor testen in de simulator: opent één scherm met proefgegevens.
/// Zit niet in de versie voor TestFlight of de App Store.
struct TrainingDemo: View {
    static var screen: String? { ProcessInfo.processInfo.environment["VENTANA_DEMO"] }
    let screen: String
    @StateObject private var holder = Holder()

    @MainActor final class Holder: ObservableObject {
        let training: TrainingModel
        init() {
            TrainingSettings.register()
            for n in 0..<3 { Holder.write(n) }
            training = TrainingModel(recorder: CameraRecorder(), link: WatchLink())
        }

        private static func write(_ n: Int) {
            let start = Date(timeIntervalSince1970: 1_797_000_000 + Double(n) * 7 * 86400)
            var s = TrainingSession(id: "demo\(n)", start: start, end: start.addingTimeInterval(3600))
            for i in 0..<240 {
                let kind = StrokeKind.allCases[[0, 0, 1, 2, 3, 4, 5, 0][i % 8]]
                let peak = (kind.overhead ? 18.0 : 11) + Double((i * 7) % 5) + Double(n) - (i > 160 ? 2 : 0)
                let posture = Posture(joints: [:], knee: 150 + Double(i % 25), elbow: 140, contact: 0.8, stance: 1.1, lean: 12)
                s.strokes.append(StrokeRecord(time: start.addingTimeInterval(Double(i) * 14), kind: kind, peak: peak, impact: 3.2,
                                              prep: 0.45, features: [], posture: posture))
                s.heart.append(HeartSample(time: start.addingTimeInterval(Double(i) * 14), bpm: 125 + 25 * sin(Double(i) / 14)))
            }
            s.drills = [DrillRecord(time: start, kind: .bandeja, goal: 20, done: 18)]
            s.marks = [MarkRecord(time: start.addingTimeInterval(600), good: true), MarkRecord(time: start.addingTimeInterval(900), good: false)]
            s.kcal = 540; s.meters = 2900; s.place = "Baan 6"
            var a = AnalysisResult(date: start, framesChecked: 1800, framesFound: 1500)
            for i in 0..<600 {
                a.positions.append(CourtSample(time: start, x: 7 + 2 * sin(Double(i)), y: i % 3 == 0 ? 2.5 + cos(Double(i)) : 7.8 + 1.5 * cos(Double(i) * 1.3)))
            }
            s.analysis = a
            let dir = TrainingModel.folder(s.id)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(s).write(to: dir.appendingPathComponent("session.json"))
        }
    }

    var body: some View {
        let t = holder.training
        switch screen {
        case "home": TrainingHomeView(training: t)
        case "detail": NavigationStack { TrainingDetailView(training: t, id: "demo2") }
        case "strokes": NavigationStack { StrokeListView(training: t, id: "demo2", kind: .smash) }
        case "stroke": NavigationStack { StrokeDetailView(training: t, sessionID: "demo2", strokeID: t.sessions.last!.strokes[0].id) }
        case "settings": NavigationStack { TrainingSettingsView(training: t) }
        case "features": NavigationStack { FeaturesView() }
        case "setup": AnalysisSetupView(training: t, session: t.sessions.last!)
        default: PhoneView()
        }
    }
}
#endif
