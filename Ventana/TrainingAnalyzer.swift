import AVFoundation
import CoreGraphics
import Foundation
import Vision

/// Een mens in beeld: gewrichten (0…1, oorsprong linksboven) en de kleur van het shirt.
struct DetectedPerson: Identifiable {
    let id = UUID()
    var joints: [String: [Double]]
    var box: CGRect
    var shirt: [Double]?
    /// Breedte gedeeld door hoogte van het beeld, om hoeken goed uit te rekenen.
    var aspect = 16.0 / 9.0

    /// Midden van de romp, om iemand te volgen.
    var center: [Double] { [box.midX, box.midY] }

    /// Plek van de voeten op de grond: tussen de enkels, anders de onderkant van het lichaam.
    var feet: [Double]? {
        let ankles = ["leftAnkle", "rightAnkle"].compactMap { joints[$0] }
        guard !ankles.isEmpty else { return nil }
        return [ankles.map { $0[0] }.reduce(0, +) / Double(ankles.count), ankles.map { $0[1] }.reduce(0, +) / Double(ankles.count)]
    }
}

/// Kijkt na de training de video terug: houding bij elke slag en positie op de baan.
/// Alles gebeurt op de iPhone zelf, met Apple's herkenning van lichaamshouding.
enum TrainingAnalyzer {
    struct Options {
        var posture: Bool
        var position: Bool
        var leftHanded: Bool
        var positionStep: Double = 2         // om de zoveel seconden de positie bepalen
    }

    struct Output {
        var postures: [UUID: Posture] = [:]
        var result = AnalysisResult(date: Date())
    }

    static func run(parts: [(part: VideoPart, url: URL)], strokes: [(id: UUID, time: Date)],
                    setup: AnalysisSetup, options: Options,
                    progress: @escaping @Sendable (Double) -> Void) async -> Output {
        let work = Task.detached(priority: .userInitiated) {
            await analyze(parts: parts, strokes: strokes, setup: setup, options: options, progress: progress)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Eén beeldje dat bekeken moet worden.
    private struct Moment {
        var time: Double                    // seconden in het bestand
        var stroke: UUID?
        var offset: Double                  // t.o.v. het raakmoment
    }

    private static func analyze(parts: [(part: VideoPart, url: URL)], strokes: [(id: UUID, time: Date)],
                                setup: AnalysisSetup, options: Options,
                                progress: @Sendable (Double) -> Void) async -> Output {
        var output = Output()
        // Je eigen helft is 10 bij 10 meter.
        var court: Homography?
        if options.position, let c = setup.corners, c.count == 4 {
            court = Homography(from: c.map { ($0[0], $0[1]) }, to: [(0, 0), (10, 0), (10, 10), (0, 10)])
        }
        let total = max(parts.reduce(0) { $0 + $1.part.duration }, 1)
        var before = 0.0

        for (part, url) in parts {
            if Task.isCancelled { break }
            var moments: [Moment] = []
            if options.posture {
                for s in strokes {
                    let t = s.time.timeIntervalSince(part.start)
                    guard t > 0.6, t < part.duration - 0.2 else { continue }
                    for offset in [-0.45, -0.2, 0, 0.1] { moments.append(Moment(time: t + offset, stroke: s.id, offset: offset)) }
                }
            }
            if court != nil {
                var t = 0.5
                while t < part.duration - 0.2 {
                    moments.append(Moment(time: t, stroke: nil, offset: 0))
                    t += options.positionStep
                }
            }
            moments.sort { $0.time < $1.time }

            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1920, height: 1920)
            var place = setup.place
            var placeTime = 0.0
            var frames: [UUID: [(offset: Double, person: DetectedPerson)]] = [:]

            for (n, m) in moments.enumerated() {
                if Task.isCancelled { break }
                let tolerance = CMTime(seconds: m.stroke == nil ? 0.5 : 0.03, preferredTimescale: 600)
                generator.requestedTimeToleranceBefore = tolerance
                generator.requestedTimeToleranceAfter = tolerance
                guard let image = try? await generator.image(at: CMTime(seconds: m.time, preferredTimescale: 600)).image else { continue }
                output.result.framesChecked += 1
                let people = autoreleasepool { detect(image) }
                if let me = pick(people, shirt: setup.shirt, place: place, elapsed: m.time - placeTime) {
                    output.result.framesFound += 1
                    place = me.center
                    placeTime = m.time
                    if let id = m.stroke {
                        frames[id, default: []].append((m.offset, me))
                    } else if let court, let feet = me.feet, let p = court.map(feet[0], feet[1]),
                              p.x > -1, p.x < 11, p.y > -1, p.y < 11 {
                        output.result.positions.append(CourtSample(time: part.start.addingTimeInterval(m.time),
                                                                   x: min(max(p.x, 0), 10), y: min(max(p.y, 0), 10)))
                    }
                }
                if n % 5 == 0 { progress(min(1, (before + m.time) / total)) }
            }
            for (id, list) in frames {
                if let posture = posture(list, leftHanded: options.leftHanded) { output.postures[id] = posture }
            }
            before += part.duration
            progress(min(1, before / total))
        }
        output.result.date = Date()
        return output
    }

    // MARK: - Mensen herkennen

    private static let names: [(VNHumanBodyPoseObservation.JointName, String)] = [
        (.nose, "nose"), (.neck, "neck"),
        (.leftShoulder, "leftShoulder"), (.rightShoulder, "rightShoulder"),
        (.leftElbow, "leftElbow"), (.rightElbow, "rightElbow"),
        (.leftWrist, "leftWrist"), (.rightWrist, "rightWrist"),
        (.leftHip, "leftHip"), (.rightHip, "rightHip"),
        (.leftKnee, "leftKnee"), (.rightKnee, "rightKnee"),
        (.leftAnkle, "leftAnkle"), (.rightAnkle, "rightAnkle"),
    ]

    /// Lijnen om het skelet te tekenen.
    static let bones: [(String, String)] = [
        ("leftShoulder", "rightShoulder"), ("leftHip", "rightHip"),
        ("leftShoulder", "leftHip"), ("rightShoulder", "rightHip"),
        ("leftShoulder", "leftElbow"), ("leftElbow", "leftWrist"),
        ("rightShoulder", "rightElbow"), ("rightElbow", "rightWrist"),
        ("leftHip", "leftKnee"), ("leftKnee", "leftAnkle"),
        ("rightHip", "rightKnee"), ("rightKnee", "rightAnkle"),
    ]

    static func detect(_ image: CGImage) -> [DetectedPerson] {
        let request = VNDetectHumanBodyPoseRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { (observation: VNHumanBodyPoseObservation) -> DetectedPerson? in
            guard let points = try? observation.recognizedPoints(.all) else { return nil }
            var joints: [String: [Double]] = [:]
            for (key, name) in names {
                // Vision telt vanaf linksonder; wij vanaf linksboven.
                if let p = points[key], p.confidence > 0.3 { joints[name] = [Double(p.location.x), 1 - Double(p.location.y)] }
            }
            guard joints.count >= 6 else { return nil }
            let xs: [Double] = joints.values.map { $0[0] }
            let ys: [Double] = joints.values.map { $0[1] }
            let x0: Double = xs.min() ?? 0, x1: Double = xs.max() ?? 0
            let y0: Double = ys.min() ?? 0, y1: Double = ys.max() ?? 0
            let box = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            return DetectedPerson(joints: joints, box: box, shirt: shirt(joints, in: image),
                                  aspect: Double(image.width) / Double(max(image.height, 1)))
        }
    }

    /// Gemiddelde kleur van het midden van de romp.
    private static func shirt(_ joints: [String: [Double]], in image: CGImage) -> [Double]? {
        let torso = ["leftShoulder", "rightShoulder", "leftHip", "rightHip"].compactMap { joints[$0] }
        guard torso.count >= 3 else { return nil }
        let w = Double(image.width), h = Double(image.height)
        let x0 = torso.map { $0[0] }.min()! * w, x1 = torso.map { $0[0] }.max()! * w
        let y0 = torso.map { $0[1] }.min()! * h, y1 = torso.map { $0[1] }.max()! * h
        // Van opzij is een romp smal: neem dan een kwart van de hoogte als breedte.
        let width = max((x1 - x0) * 0.6, (y1 - y0) * 0.25), mid = (x0 + x1) / 2
        let rect = CGRect(x: mid - width / 2, y: y0 + (y1 - y0) * 0.15, width: width, height: (y1 - y0) * 0.6).integral
        guard rect.width >= 2, rect.height >= 2, let crop = image.cropping(to: rect) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let ok = pixel.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return ok ? pixel.prefix(3).map { Double($0) / 255 } : nil
    }

    /// Wie ben jij? De beste combinatie van shirtkleur en afstand tot waar je net stond.
    /// Is niemand een goede match, dan liever niets dan de verkeerde speler.
    static func pick(_ people: [DetectedPerson], shirt: [Double]?, place: [Double]?, elapsed: Double) -> DetectedPerson? {
        // Niets aangewezen: de grootste persoon, dus wie het dichtst bij de camera staat.
        guard let shirt else { return people.max { $0.box.height < $1.box.height } }
        let scored = people.compactMap { p -> (DetectedPerson, Double)? in
            guard let color = p.shirt else { return nil }
            var sum = 0.0
            for (a, b) in zip(color, shirt) { sum += (a - b) * (a - b) }
            let c = sum.squareRoot()
            guard c < 0.35 else { return nil }
            var d = 0.0
            if let place {
                let dx = p.center[0] - place[0], dy = p.center[1] - place[1]
                // Hoe langer geleden, hoe minder de vorige plek zegt.
                d = (dx * dx + dy * dy).squareRoot() / (1 + max(0, elapsed))
            }
            return (p, c * 2 + d)
        }
        return scored.min { $0.1 < $1.1 }?.0
    }

    // MARK: - Houding

    private static func posture(_ frames: [(offset: Double, person: DetectedPerson)], leftHanded: Bool) -> Posture? {
        guard let hit = frames.min(by: { abs($0.offset) < abs($1.offset) }), abs(hit.offset) <= 0.1 else { return nil }
        let j = hit.person.joints, aspect = hit.person.aspect
        let side = leftHanded ? "left" : "right"
        var p = Posture(joints: j)
        p.knee = frames.flatMap { f in
            ["left", "right"].compactMap { angle(f.person.joints, $0 + "Hip", $0 + "Knee", $0 + "Ankle", aspect) }
        }.min()
        p.elbow = angle(j, side + "Shoulder", side + "Elbow", side + "Wrist", aspect)
        if let shoulder = middle(j, "leftShoulder", "rightShoulder"), let hip = middle(j, "leftHip", "rightHip") {
            let dx = shoulder[0] - hip[0], dy = hip[1] - shoulder[1]
            // Voor hoeken en afstanden eerst breedte en hoogte naar gelijke eenheden.
            let torso = (dx * dx * aspect * aspect + dy * dy).squareRoot()
            if torso > 0.01 {
                if let wrist = j[side + "Wrist"] { p.contact = (hip[1] - wrist[1]) / torso }
                if let l = j["leftAnkle"], let r = j["rightAnkle"] {
                    let ax = (l[0] - r[0]) * aspect, ay = l[1] - r[1]
                    p.stance = (ax * ax + ay * ay).squareRoot() / torso
                }
                p.lean = abs(atan2(dx * aspect, dy)) * 180 / .pi
            }
        }
        return p
    }

    private static func middle(_ j: [String: [Double]], _ a: String, _ b: String) -> [Double]? {
        guard let p = j[a] ?? j[b], let q = j[b] ?? j[a] else { return nil }
        return [(p[0] + q[0]) / 2, (p[1] + q[1]) / 2]
    }

    /// Hoek bij `b` in graden.
    static func angle(_ j: [String: [Double]], _ a: String, _ b: String, _ c: String,
                      _ aspect: Double) -> Double? {
        guard let p = j[a], let q = j[b], let r = j[c] else { return nil }
        let ux = (p[0] - q[0]) * aspect, uy = p[1] - q[1], vx = (r[0] - q[0]) * aspect, vy = r[1] - q[1]
        let lu = (ux * ux + uy * uy).squareRoot(), lv = (vx * vx + vy * vy).squareRoot()
        guard lu > 0.001, lv > 0.001 else { return nil }
        return acos(min(1, max(-1, (ux * vx + uy * vy) / (lu * lv)))) * 180 / .pi
    }

    // MARK: - Los beeldje (voor het aanwijzen en de slagpagina)

    static func frame(_ session: TrainingSession, at time: Date, size: CGFloat = 1920) async -> CGImage? {
        guard let part = session.parts.first(where: { $0.start <= time && time < $0.end }) else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: TrainingModel.url(part, in: session.id)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size, height: size)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        return try? await generator.image(at: CMTime(seconds: time.timeIntervalSince(part.start), preferredTimescale: 600)).image
    }
}
