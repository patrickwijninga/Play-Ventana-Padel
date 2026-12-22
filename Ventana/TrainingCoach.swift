import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Tips op basis van vaste regels, en een verslag van het taalmodel op de iPhone.
enum TrainingCoach {
    struct Tip: Identifiable {
        let id = UUID()
        var good: Bool
        var text: String
    }

    /// Alleen tips die uit de gemeten cijfers volgen. Zijn er te weinig gegevens, dan geen tip.
    static func tips(for s: TrainingSession, earlier: [TrainingSession]) -> [Tip] {
        let stats = TrainingStats(s)
        var out: [Tip] = []

        if let z = stats.zones {
            let net = Int((z[0] * 100).rounded()), middle = Int((z[1] * 100).rounded())
            if z[0] >= 0.45 { out.append(Tip(good: true, text: String(localized: "You were at the net \(net)% of the time. That is where most points are won."))) }
            if z[1] >= 0.35 { out.append(Tip(good: false, text: String(localized: "You spent \(middle)% in between the net and the back. Choose: move up to the net, or stay back."))) }
            if z[0] < 0.2 { out.append(Tip(good: false, text: String(localized: "Only \(net)% of the time at the net. Try to move up together after a deep lob."))) }
        }
        if let knee = stats.knee {
            let k = Int(knee.rounded())
            if knee > 160 { out.append(Tip(good: false, text: String(localized: "Your knees are almost straight when you hit (about \(k)°). Get lower before the ball arrives."))) }
            if knee < 140 { out.append(Tip(good: true, text: String(localized: "You bend your knees well when you hit (about \(k)°)."))) }
        }
        if let fade = stats.fade {
            let p = Int((abs(fade) * 100).rounded())
            if fade < -0.1 { out.append(Tip(good: false, text: String(localized: "Your swing was \(p)% slower at the end than at the start. That may be fatigue."))) }
            if fade > -0.03 { out.append(Tip(good: true, text: String(localized: "You kept your swing speed up until the end."))) }
        }
        if stats.total >= 60 {
            let back = s.strokes.filter { $0.kind.backhandSide }.count
            let share = Int((Double(back) / Double(stats.total) * 100).rounded())
            if share < 20 { out.append(Tip(good: false, text: String(localized: "Only \(share)% of your strokes were backhands. Plan a backhand drill next time."))) }
        }
        // Vergelijken met je eigen vorige trainingen, per type slag.
        let old = earlier.suffix(5).flatMap(\.strokes)
        for item in stats.perKind where item.count >= 10 {
            let speeds = old.filter { $0.kind == item.kind }.map(\.speed)
            guard speeds.count >= 20, let base = TrainingStats.mean(speeds), base > 0 else { continue }
            let change = item.speed / base - 1
            let p = Int((abs(change) * 100).rounded())
            if change > 0.08 { out.append(Tip(good: true, text: String(localized: "\(item.kind.title): \(p)% faster than in your last trainings."))) }
            if change < -0.08 { out.append(Tip(good: false, text: String(localized: "\(item.kind.title): \(p)% slower than in your last trainings."))) }
        }
        return out
    }

    /// Is het taalmodel op deze iPhone te gebruiken?
    static var aiAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    /// Kort verslag, alleen op basis van de gemeten cijfers. Blijft op de iPhone.
    static func report(for s: TrainingSession, earlier: [TrainingSession]) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), SystemLanguageModel.default.isAvailable, !s.strokes.isEmpty else { return nil }
        let dutch = Bundle.main.preferredLocalizations.first?.hasPrefix("nl") ?? false
        let session = LanguageModelSession(instructions: """
            You are a friendly, down-to-earth padel coach. You write to the player directly, in \(dutch ? "Dutch (informal, je/jij)" : "English").
            Use only the measurements you are given. Never invent numbers, events or causes. \
            Stroke types and speeds are estimates from a watch, so do not present them as exact.
            Write at most 120 words of plain text without headings or lists: first what went well, then one or two \
            things to work on, then one concrete drill for next time.
            """)
        do {
            let text = try await session.respond(to: facts(s, earlier: earlier)).content
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }

    /// De cijfers als platte tekst voor het taalmodel.
    static func facts(_ s: TrainingSession, earlier: [TrainingSession]) -> String {
        let stats = TrainingStats(s)
        var lines = ["Duration: \(Int(s.duration / 60)) minutes", "Strokes: \(stats.total)"]
        for k in stats.perKind { lines.append("\(k.kind.rawValue): \(k.count) strokes, average swing about \(Int(k.speed)) km/h") }
        if let hr = stats.averageHeart, let top = stats.maxHeart { lines.append("Heart rate: average \(Int(hr)), highest \(Int(top))") }
        if let z = stats.zones {
            lines.append("Position: \(Int(z[0] * 100))% at the net, \(Int(z[1] * 100))% in between, \(Int(z[2] * 100))% at the back")
        }
        if let knee = stats.knee { lines.append("Typical knee angle when hitting: \(Int(knee)) degrees (180 is straight)") }
        for d in s.drills { lines.append("Drill: \(d.done) of \(d.goal) \(d.kind.rawValue)") }
        for tip in tips(for: s, earlier: earlier) { lines.append((tip.good ? "Good: " : "To improve: ") + tip.text) }
        return lines.joined(separator: "\n")
    }
}
