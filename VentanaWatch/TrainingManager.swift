import Foundation
import Combine
import CoreMotion
import WatchKit

/// Instellingen die op de iPhone staan en naar de Watch gaan.
struct TrainingConfig: Equatable {
    var enabled = true
    var strokes = true
    var haptic = false
    var heartRate = true
    var leftHanded = false
    var sensitivity = 1
    var hrAlert = false
    var hrLimit = 175
    var showVAR = true

    init() {}

    init(_ d: [String: Any]) {
        enabled = d["on"] as? Bool ?? true
        strokes = d["strokes"] as? Bool ?? true
        haptic = d["haptic"] as? Bool ?? false
        heartRate = d["hr"] as? Bool ?? true
        leftHanded = d["left"] as? Bool ?? false
        sensitivity = d["sens"] as? Int ?? 1
        hrAlert = d["alert"] as? Bool ?? false
        hrLimit = d["limit"] as? Int ?? 175
        showVAR = d["var"] as? Bool ?? true
    }
}

/// Training op de Watch: meet slagen, houdt oefeningen bij en stuurt alles naar de iPhone.
@MainActor
final class TrainingManager: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var start: Date?
    @Published private(set) var count = 0
    @Published private(set) var last: DetectedStroke?
    @Published private(set) var drill: StrokeKind?
    @Published private(set) var drillGoal = 20
    @Published private(set) var drillCount = 0
    @Published private(set) var motionAvailable = true

    var config = TrainingConfig()

    private let motion = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "ventana.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private var pending: [[String: Any]] = []
    private var heartRates: [[Double]] = []
    private var flushTimer: Timer?
    private var lastAlert = Date.distantPast
    private weak var workout: WorkoutManager?

    // MARK: - Begin en einde

    /// `tell`: de iPhone laten weten dat er een training begint (niet als de iPhone zelf de opdracht gaf).
    func begin(workout: WorkoutManager, tell: Bool = true) {
        guard !active else { return }
        active = true
        start = Date()
        count = 0
        last = nil
        clearDrill()
        pending = []
        heartRates = []
        if !workout.running { workout.start() }
        if config.strokes { startMotion() }
        self.workout = workout
        flushTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sampleHeart(self.workout)
                self.flush(self.workout)
            }
        }
        WKInterfaceDevice.current().play(.start)
        if tell { PhoneLink.shared.send(["type": "trainstart"]) }
    }

    func finish(workout: WorkoutManager, tell: Bool = true) {
        guard active else { return }
        motion.stopDeviceMotionUpdates()
        flushTimer?.invalidate()
        flushTimer = nil
        sampleHeart(workout)
        flush(workout)
        active = false
        WKInterfaceDevice.current().play(.stop)
        if tell { PhoneLink.shared.send(["type": "trainstop"]) }
        workout.stop()
    }

    // MARK: - Slagen

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { motionAvailable = false; return }
        motionAvailable = true
        let device = WKInterfaceDevice.current()
        var detector = StrokeDetector()
        detector.sensitivity = .init(rawValue: config.sensitivity) ?? .normal
        detector.leftHanded = config.leftHanded
        // Linkerpols met de kroon rechts (de standaard): de x-as wijst naar de hand. Rechterpols: andersom.
        let crownRight = device.crownOrientation == .right
        detector.handAxis = (device.wristLocation == .left) == crownRight ? 1 : -1

        // Sensortijd loopt vanaf het opstarten van de Watch: omrekenen naar kloktijd.
        let offset = Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
        let box = DetectorBox(detector)
        motion.deviceMotionUpdateInterval = 1.0 / 100
        motion.startDeviceMotionUpdates(to: motionQueue) { [weak self] data, _ in
            guard let d = data else { return }
            let r = d.rotationRate, a = d.userAcceleration, g = d.gravity
            let sample = MotionSample(t: d.timestamp, rot: SIMD3(r.x, r.y, r.z),
                                      acc: SIMD3(a.x, a.y, a.z), grav: SIMD3(g.x, g.y, g.z))
            guard let stroke = box.detector.add(sample) else { return }
            let time = stroke.t + offset
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.register(stroke, at: time) } }
        }
    }

    private func register(_ stroke: DetectedStroke, at time: TimeInterval) {
        guard active else { return }
        count += 1
        last = stroke
        var item: [String: Any] = ["t": time, "k": stroke.kind.rawValue, "r": stroke.peak,
                                   "i": stroke.impact, "p": stroke.prep, "f": stroke.features]
        if let drill {
            item["d"] = drill.rawValue
            drillCount += 1
            if drillCount == drillGoal {
                WKInterfaceDevice.current().play(.success)
                PhoneLink.shared.send(["type": "traindrill", "kind": drill.rawValue, "goal": drillGoal, "done": drillCount])
                pending.append(item)
                clearDrill()
                return
            }
        }
        pending.append(item)
        if config.haptic { WKInterfaceDevice.current().play(.click) }
    }

    // MARK: - Oefeningen en markeringen

    func startDrill(_ kind: StrokeKind, goal: Int) {
        drill = kind
        drillGoal = goal
        drillCount = 0
        WKInterfaceDevice.current().play(.start)
    }

    func stopDrill() {
        if let drill, drillCount > 0 {
            PhoneLink.shared.send(["type": "traindrill", "kind": drill.rawValue, "goal": drillGoal, "done": drillCount])
        }
        clearDrill()
    }

    private func clearDrill() {
        drill = nil
        drillCount = 0
    }

    /// Moment vastleggen om later terug te kijken: goed of fout.
    func mark(good: Bool) {
        WKInterfaceDevice.current().play(good ? .success : .click)
        PhoneLink.shared.send(["type": "trainmark", "good": good])
    }

    // MARK: - Naar de iPhone

    private func sampleHeart(_ workout: WorkoutManager?) {
        guard config.heartRate, let bpm = workout?.heartRate, bpm > 0 else { return }
        heartRates.append([Date().timeIntervalSince1970, bpm])
        if config.hrAlert, bpm >= Double(config.hrLimit), Date().timeIntervalSince(lastAlert) > 60 {
            lastAlert = Date()
            WKInterfaceDevice.current().play(.notification)
        }
    }

    private func flush(_ workout: WorkoutManager?) {
        guard !pending.isEmpty || !heartRates.isEmpty else { return }
        var message: [String: Any] = ["type": "traindata", "strokes": pending, "hr": heartRates]
        if let workout {
            message["kcal"] = workout.energy
            message["meters"] = workout.distance
        }
        pending = []
        heartRates = []
        PhoneLink.shared.send(message)
    }
}

/// De detector wordt alleen op de bewegingswachtrij gebruikt.
private final class DetectorBox: @unchecked Sendable {
    var detector: StrokeDetector
    init(_ detector: StrokeDetector) { self.detector = detector }
}
