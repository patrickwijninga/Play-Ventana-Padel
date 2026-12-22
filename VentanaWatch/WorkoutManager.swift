import Foundation
import Combine
import HealthKit

/// Een training houdt de Watch-app actief als je je pols laat zakken,
/// en zet de sessie in Gezondheid/Fitness. Geeft ook hartslag, energie en afstand door.
final class WorkoutManager: NSObject, ObservableObject, HKLiveWorkoutBuilderDelegate {
    @Published private(set) var running = false
    @Published private(set) var heartRate = 0.0       // slagen per minuut, 0 = nog niets gemeten
    @Published private(set) var energy = 0.0          // kcal
    @Published private(set) var distance = 0.0        // meter

    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var starting = false
    private var cancelled = false

    func start() {
        guard session == nil, !starting, HKHealthStore.isHealthDataAvailable() else { return }
        starting = true
        cancelled = false
        let share: Set<HKSampleType> = [HKObjectType.workoutType(), HKQuantityType(.activeEnergyBurned),
                                        HKQuantityType(.distanceWalkingRunning)]
        let read: Set<HKObjectType> = [HKQuantityType(.heartRate), HKQuantityType(.activeEnergyBurned),
                                       HKQuantityType(.distanceWalkingRunning)]
        store.requestAuthorization(toShare: share, read: read) { _, _ in
            DispatchQueue.main.async { self.begin() }
        }
    }

    private func begin() {
        defer { starting = false }
        guard !cancelled else { return }
        heartRate = 0
        energy = 0
        distance = 0
        let config = HKWorkoutConfiguration()
        config.activityType = .tennis      // geen aparte padel-categorie gebruikt; tennis komt het dichtst in de buurt
        config.locationType = .indoor
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            let b = s.associatedWorkoutBuilder()
            let source = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
            source.enableCollection(for: HKQuantityType(.distanceWalkingRunning), predicate: nil)
            b.dataSource = source
            b.delegate = self
            session = s
            builder = b
            let now = Date()
            s.startActivity(with: now)
            b.beginCollection(withStart: now) { _, _ in }
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        cancelled = true
        guard let s = session, let b = builder else { return }
        s.end()
        b.endCollection(withEnd: Date()) { _, _ in
            b.finishWorkout { _, _ in }
        }
        session = nil
        builder = nil
        running = false
    }

    // MARK: - HKLiveWorkoutBuilderDelegate

    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        let hr = workoutBuilder.statistics(for: HKQuantityType(.heartRate))?.mostRecentQuantity()?
            .doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        let kcal = workoutBuilder.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?
            .doubleValue(for: .kilocalorie())
        let meters = workoutBuilder.statistics(for: HKQuantityType(.distanceWalkingRunning))?.sumQuantity()?
            .doubleValue(for: .meter())
        DispatchQueue.main.async {
            if let hr { self.heartRate = hr }
            if let kcal { self.energy = kcal }
            if let meters { self.distance = meters }
        }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}
