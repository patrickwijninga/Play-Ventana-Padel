import Foundation
import Combine
import HealthKit

/// Een training houdt de Watch-app actief als je je pols laat zakken,
/// en zet de sessie in Gezondheid/Fitness.
final class WorkoutManager: NSObject, ObservableObject {
    @Published private(set) var running = false

    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var starting = false

    func start() {
        guard session == nil, !starting, HKHealthStore.isHealthDataAvailable() else { return }
        starting = true
        let share: Set<HKSampleType> = [HKObjectType.workoutType(), HKQuantityType(.activeEnergyBurned)]
        let read: Set<HKObjectType> = [HKQuantityType(.heartRate), HKQuantityType(.activeEnergyBurned)]
        store.requestAuthorization(toShare: share, read: read) { _, _ in
            DispatchQueue.main.async { self.begin() }
        }
    }

    private func begin() {
        defer { starting = false }
        let config = HKWorkoutConfiguration()
        config.activityType = .tennis      // geen aparte padel-categorie gebruikt; tennis komt het dichtst in de buurt
        config.locationType = .indoor
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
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
        guard let s = session, let b = builder else { return }
        s.end()
        b.endCollection(withEnd: Date()) { _, _ in
            b.finishWorkout { _, _ in }
        }
        session = nil
        builder = nil
        running = false
    }
}
