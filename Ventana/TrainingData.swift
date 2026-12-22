import Foundation

/// Soorten slagen. Zelfde namen als op de Watch (StrokeCore.swift).
enum StrokeKind: String, Codable, CaseIterable, Identifiable {
    case forehand, backhand, forehandVolley, backhandVolley, bandeja, smash
    var id: String { rawValue }

    var title: String {
        switch self {
        case .forehand: return String(localized: "Forehand")
        case .backhand: return String(localized: "Backhand")
        case .forehandVolley: return String(localized: "Forehand volley")
        case .backhandVolley: return String(localized: "Backhand volley")
        case .bandeja: return String(localized: "Bandeja")
        case .smash: return String(localized: "Smash")
        }
    }

    var overhead: Bool { self == .bandeja || self == .smash }
    var backhandSide: Bool { self == .backhand || self == .backhandVolley }
}

/// Houding op het raakmoment, uit het videobeeld.
struct Posture: Codable {
    /// Gewrichten: naam -> [x, y], 0…1 in het beeld, oorsprong linksboven.
    var joints: [String: [Double]]
    var knee: Double?              // kleinste kniehoek rond de slag (180 = gestrekt)
    var elbow: Double?             // elleboog van de slagarm op het raakmoment
    var contact: Double?           // hoogte van de pols: 0 = heup, 1 = schouder, daarboven = boven de schouder
    var stance: Double?            // afstand tussen de voeten, in romplengtes
    var lean: Double?              // hoek van de romp met verticaal
}

struct StrokeRecord: Codable, Identifiable {
    var id = UUID()
    var time: Date
    var kind: StrokeKind
    var peak: Double               // draaisnelheid, rad/s
    var impact: Double
    var prep: Double
    var features: [Double]
    var drill: StrokeKind?
    var corrected: Bool? = nil     // type met de hand aangepast
    var posture: Posture? = nil

    /// Geschatte snelheid van de hand met racket. Een schatting: de Watch meet draaiing, niet het racketblad.
    var speed: Double { peak * 0.7 * 3.6 }
}

struct HeartSample: Codable { var time: Date; var bpm: Double }
struct MarkRecord: Codable, Identifiable { var id = UUID(); var time: Date; var good: Bool }
struct DrillRecord: Codable, Identifiable { var id = UUID(); var time: Date; var kind: StrokeKind; var goal: Int; var done: Int }

/// Eén videobestand van een training (de opname wordt in stukken bewaard).
struct VideoPart: Codable, Equatable {
    var file: String
    var start: Date
    var duration: Double
    var end: Date { start.addingTimeInterval(duration) }
}

/// Plek op je eigen helft in meters. x: 0 = links, 10 = rechts (kijkend naar het net). y: 0 = net, 10 = achterwand.
struct CourtSample: Codable { var time: Date; var x: Double; var y: Double }

/// Wat de gebruiker vooraf aanwijst: wie hij is en waar de baan ligt.
struct AnalysisSetup: Codable, Equatable {
    var shirt: [Double]? = nil          // gemiddelde kleur van het shirt, r g b 0…1
    var place: [Double]? = nil          // waar je stond bij het aanwijzen, 0…1
    /// Hoeken van je eigen helft in beeld: net links, net rechts, achter rechts, achter links.
    var corners: [[Double]]? = nil
}

struct AnalysisResult: Codable {
    var date: Date
    var positions: [CourtSample] = []
    var framesChecked = 0
    var framesFound = 0
}

struct TrainingSession: Codable, Identifiable {
    var id = UUID().uuidString
    var start: Date
    var end: Date?
    var strokes: [StrokeRecord] = []
    var heart: [HeartSample] = []
    var marks: [MarkRecord] = []
    var drills: [DrillRecord] = []
    var parts: [VideoPart] = []
    var kcal: Double? = nil
    var meters: Double? = nil
    var place: String? = nil
    var setup: AnalysisSetup? = nil
    var analysis: AnalysisResult? = nil
    var coachText: String? = nil

    var duration: TimeInterval { (end ?? Date()).timeIntervalSince(start) }
}

// MARK: - Schakelaars

/// Alle instellingen voor training. Elke functie kan los aan of uit.
enum TrainingSettings {
    static let defaults: [String: Any] = [
        "training.on": true, "training.film": true, "training.strokes": true, "training.haptic": false,
        "training.hr": true, "training.hralert": false, "training.hrlimit": 175,
        "training.left": false, "training.sensitivity": 1, "training.learn": true,
        "training.posture": true, "training.position": true, "training.tips": true, "training.ai": true,
        "training.saver": false, "training.photos": false, "training.cleanup": false, "training.cleanupdays": 30,
        "feature.var": true, "feature.scoreboard": true, "feature.logo": true, "feature.dim": true,
    ]

    static func register() { UserDefaults.standard.register(defaults: defaults) }
    static func on(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }
    static func int(_ key: String) -> Int { UserDefaults.standard.integer(forKey: key) }

    /// Wat de Watch moet weten.
    static var watchConfig: [String: Any] {
        ["on": on("training.on"), "strokes": on("training.strokes"), "haptic": on("training.haptic"),
         "hr": on("training.hr"), "alert": on("training.hralert"), "limit": int("training.hrlimit"),
         "left": on("training.left"), "sens": int("training.sensitivity"), "var": on("feature.var")]
    }
}

// MARK: - Rekenwerk

/// Zet een punt in beeld om naar een plek op de baan, met vier aangewezen hoeken.
struct Homography {
    private let h: [Double]

    /// `from`: vier punten in beeld. `to`: dezelfde vier punten op de baan.
    init?(from: [(Double, Double)], to: [(Double, Double)]) {
        guard from.count == 4, to.count == 4 else { return nil }
        var m: [[Double]] = []
        for i in 0..<4 {
            let (x, y) = from[i], (u, v) = to[i]
            m.append([x, y, 1, 0, 0, 0, -u * x, -u * y, u])
            m.append([0, 0, 0, x, y, 1, -v * x, -v * y, v])
        }
        for c in 0..<8 {
            guard let p = (c..<8).max(by: { abs(m[$0][c]) < abs(m[$1][c]) }), abs(m[p][c]) > 1e-9 else { return nil }
            m.swapAt(c, p)
            for r in 0..<8 where r != c {
                let f = m[r][c] / m[c][c]
                if f == 0 { continue }
                for k in c..<9 { m[r][k] -= f * m[c][k] }
            }
        }
        h = (0..<8).map { m[$0][8] / m[$0][$0] }
    }

    func map(_ x: Double, _ y: Double) -> (x: Double, y: Double)? {
        let w = h[6] * x + h[7] * y + 1
        guard abs(w) > 1e-9 else { return nil }
        return ((h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w)
    }
}

/// Zones op je eigen helft, op afstand van het net.
enum CourtZone: Int, CaseIterable {
    case net, middle, back
    init(y: Double) { self = y < 4 ? .net : y < 7 ? .middle : .back }
    var title: String {
        switch self {
        case .net: return String(localized: "At the net")
        case .middle: return String(localized: "In between")
        case .back: return String(localized: "At the back")
        }
    }
}

/// Leert van je eigen slagen: oefeningen en correcties zijn voorbeelden waar het type zeker van is.
struct StrokeLearner: Codable {
    struct Example: Codable { var kind: StrokeKind; var features: [Double] }
    private(set) var examples: [Example] = []

    // Bereik per kenmerk, zodat ze even zwaar tellen: piek, draairichting, armhoogte, schok, duur, polsrol.
    private static let scale = [8.0, 0.6, 0.4, 3.0, 0.15, 0.6]
    static let needed = 8

    mutating func add(_ kind: StrokeKind, _ features: [Double]) {
        guard features.count == Self.scale.count else { return }
        examples.append(Example(kind: kind, features: features))
        // Per type hooguit de laatste 60 voorbeelden.
        let same = examples.indices.filter { examples[$0].kind == kind }
        if same.count > 60, let oldest = same.first { examples.remove(at: oldest) }
    }

    func count(_ kind: StrokeKind) -> Int { examples.filter { $0.kind == kind }.count }

    /// Pas bruikbaar met genoeg voorbeelden van minstens twee types.
    /// Een type zonder genoeg voorbeelden laten we met rust: dan blijft de eerste schatting staan.
    func classify(_ features: [Double], guess: StrokeKind) -> StrokeKind {
        let known = StrokeKind.allCases.filter { count($0) >= Self.needed }
        guard known.count >= 2, known.contains(guess), features.count == Self.scale.count else { return guess }
        let nearest = examples.filter { known.contains($0.kind) }
            .map { e -> (StrokeKind, Double) in
                let d = zip(zip(e.features, features), Self.scale).reduce(0.0) { sum, item in
                    let diff = (item.0.0 - item.0.1) / item.1
                    return sum + diff * diff
                }
                return (e.kind, d)
            }
            .sorted { $0.1 < $1.1 }
            .prefix(5)
        var votes: [StrokeKind: Double] = [:]
        for (kind, d) in nearest { votes[kind, default: 0] += 1 / (0.1 + d) }
        return votes.max { $0.value < $1.value }?.key ?? guess
    }
}

/// Cijfers van één training.
struct TrainingStats {
    var perKind: [(kind: StrokeKind, count: Int, speed: Double)] = []
    var total = 0
    var topSpeed: Double?
    var averageHeart: Double?
    var maxHeart: Double?
    var zones: [Double]?                 // aandeel net / midden / achter
    var knee: Double?
    var fade: Double?                    // snelheid laatste derde t.o.v. eerste derde, -0.1 = 10 % minder
    var perMinute: Double?

    init(_ s: TrainingSession) {
        total = s.strokes.count
        for kind in StrokeKind.allCases {
            let list = s.strokes.filter { $0.kind == kind }
            if !list.isEmpty { perKind.append((kind, list.count, Self.mean(list.map(\.speed)) ?? 0)) }
        }
        topSpeed = s.strokes.map(\.speed).max()
        averageHeart = Self.mean(s.heart.map(\.bpm))
        maxHeart = s.heart.map(\.bpm).max()
        if s.duration > 60, total > 0 { perMinute = Double(total) / (s.duration / 60) }
        if let positions = s.analysis?.positions, positions.count >= 20 {
            var counts = [0.0, 0, 0]
            for p in positions { counts[CourtZone(y: p.y).rawValue] += 1 }
            zones = counts.map { $0 / Double(positions.count) }
        }
        let knees = s.strokes.compactMap { $0.posture?.knee }.sorted()
        if knees.count >= 5 { knee = knees[knees.count / 2] }

        // Alleen eerlijk te vergelijken binnen hetzelfde type: per slag de afwijking van het gemiddelde van dat type.
        if total >= 45 {
            let base = Dictionary(uniqueKeysWithValues: perKind.map { ($0.kind, max($0.speed, 0.1)) })
            let relative = s.strokes.sorted { $0.time < $1.time }.map { $0.speed / (base[$0.kind] ?? 1) }
            let third = relative.count / 3
            if let a = Self.mean(Array(relative.prefix(third))), let b = Self.mean(Array(relative.suffix(third))), a > 0 {
                fade = b / a - 1
            }
        }
    }

    static func mean(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
    func count(_ kind: StrokeKind) -> Int { perKind.first { $0.kind == kind }?.count ?? 0 }
}
