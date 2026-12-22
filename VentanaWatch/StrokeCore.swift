import Foundation

/// Soorten slagen die de Watch probeert te herkennen. De namen (rawValue) gaan zo naar de iPhone.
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
}

/// Eén meting van de bewegingssensoren (100 keer per seconde).
struct MotionSample {
    var t: TimeInterval                 // seconden, oplopend
    var rot: SIMD3<Double>              // draaisnelheid, rad/s
    var acc: SIMD3<Double>              // versnelling zonder zwaartekracht, g
    var grav: SIMD3<Double>             // richting van de zwaartekracht, g
}

/// Een herkende slag met de kenmerken waaruit het type is afgeleid.
struct DetectedStroke {
    var t: TimeInterval                 // tijdstip van de hoogste zwaaisnelheid
    var kind: StrokeKind
    var peak: Double                    // hoogste draaisnelheid, rad/s
    var impact: Double                  // schok rond het raakmoment, g
    var prep: Double                    // seconden van stilstand tot de hoogste snelheid
    var features: [Double]              // [piek, draairichting, armhoogte, schok, duur, polsrol]
}

/// Herkent slagen in de sensordata. Alleen rekenwerk, zonder CoreMotion, zodat het los te testen is.
/// De Watch moet aan de arm met het racket zitten.
struct StrokeDetector {
    enum Sensitivity: Int { case low = 0, normal = 1, high = 2
        var threshold: Double { [12, 9, 6.5][rawValue] }
    }

    var sensitivity: Sensitivity = .normal
    var leftHanded = false
    /// +1 als de x-as van de Watch naar de hand wijst, -1 als hij naar de elleboog wijst.
    var handAxis: Double = 1

    private var buffer: [MotionSample] = []
    private var peakIndexTime: TimeInterval?
    private var peakValue = 0.0
    private var blockedUntil: TimeInterval = -1

    private let history = 1.5           // zoveel seconden bewaren
    private let tail = 0.18             // zo lang na de piek nog kijken (raakmoment)
    private let refractory = 0.45       // zo lang geen nieuwe slag

    mutating func add(_ s: MotionSample) -> DetectedStroke? {
        buffer.append(s)
        if let first = buffer.first, s.t - first.t > history + 0.3 {
            buffer.removeAll { s.t - $0.t > history }
        }
        guard s.t >= blockedUntil else { return nil }

        let m = length(s.rot)
        let limit = sensitivity.threshold
        if m > limit * 0.6, m > peakValue {
            peakValue = m
            peakIndexTime = s.t
            return nil
        }
        guard let peakTime = peakIndexTime, s.t - peakTime >= tail else { return nil }

        let found = evaluate(peakTime: peakTime, peak: peakValue, limit: limit)
        peakIndexTime = nil
        peakValue = 0
        if found != nil { blockedUntil = peakTime + refractory }
        return found
    }

    private func evaluate(peakTime: TimeInterval, peak: Double, limit: Double) -> DetectedStroke? {
        let near = buffer.filter { abs($0.t - peakTime) <= tail }
        guard near.count >= 5, let top = near.min(by: { abs($0.t - peakTime) < abs($1.t - peakTime) }) else { return nil }

        // Schok: grootste sprong in versnelling tussen twee metingen. Een geraakte bal geeft een scherpe piek.
        var impact = 0.0
        for (a, b) in zip(near, near.dropFirst()) { impact = max(impact, length(b.acc - a.acc)) }

        // Hard genoeg gedraaid, of iets minder hard maar met een duidelijke schok (blokvolley).
        guard peak >= limit || impact >= 2.5 else { return nil }

        // Draairichting om de verticale as. Rechtshandig: forehand draait van boven gezien linksom.
        let up = -normalize(top.grav)
        let yaw = dot(top.rot, up) * (leftHanded ? -1 : 1)
        // Hoe hoog wijst de onderarm (-1 = recht omlaag, 1 = recht omhoog)?
        let elevation = near.filter { abs($0.t - peakTime) <= 0.1 }
            .map { -normalize($0.grav).x * handAxis }.max() ?? 0
        let duration = widthAboveHalf(peakTime: peakTime, peak: peak)
        let roll = top.rot.x * handAxis
        let prep = prepTime(peakTime: peakTime)

        let kind = Self.classify(peak: peak, yaw: yaw, elevation: elevation, duration: duration)
        return DetectedStroke(t: peakTime, kind: kind, peak: peak, impact: impact, prep: prep,
                              features: [peak, yaw / max(peak, 0.1), elevation, impact, duration, roll / max(peak, 0.1)])
    }

    /// Eerste indeling met vaste grenzen. De iPhone verbetert dit met je eigen voorbeelden.
    static func classify(peak: Double, yaw: Double, elevation: Double, duration: Double) -> StrokeKind {
        if elevation > 0.35 { return peak >= 16 ? .smash : .bandeja }
        let short = duration < 0.16 && peak < 12
        if yaw >= 0 { return short ? .forehandVolley : .forehand }
        return short ? .backhandVolley : .backhand
    }

    /// Hoe lang de draaisnelheid rond de piek boven de helft blijft.
    private func widthAboveHalf(peakTime: TimeInterval, peak: Double) -> Double {
        var lo = peakTime, hi = peakTime
        for s in buffer.reversed() where s.t <= peakTime {
            if length(s.rot) < peak / 2 { break }
            lo = s.t
        }
        for s in buffer where s.t >= peakTime {
            if length(s.rot) < peak / 2 { break }
            hi = s.t
        }
        return hi - lo
    }

    /// Tijd vanaf het laatste rustige moment tot de piek: hoe vroeg de beweging begon.
    private func prepTime(peakTime: TimeInterval) -> Double {
        let before = buffer.filter { $0.t < peakTime }
        guard let calm = before.last(where: { length($0.rot) < 1.5 }) ?? before.first else { return 0 }
        return peakTime - calm.t
    }

    private func length(_ v: SIMD3<Double>) -> Double { (v.x * v.x + v.y * v.y + v.z * v.z).squareRoot() }
    private func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
    private func normalize(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let l = length(v)
        return l > 0.0001 ? v / l : SIMD3(0, 0, -1)
    }
}
