import SwiftUI
import WatchKit

/// Trainingspagina op de Watch: start/stop, slagen tellen, oefeningen en momenten markeren.
struct TrainingWatchView: View {
    @ObservedObject var training: TrainingManager
    @ObservedObject var workout: WorkoutManager
    @ObservedObject var link: PhoneLink
    @State private var showDrills = false
    @State private var askStop = false

    var body: some View {
        ScrollView {
            if training.active { live } else { idle }
        }
        .sheet(isPresented: $showDrills) { DrillPicker(training: training) }
        .confirmationDialog("Stop training?", isPresented: $askStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { training.finish(workout: workout) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var idle: some View {
        VStack(spacing: 8) {
            Image(systemName: "figure.tennis")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Color.ventanaGold)
            Text("Training").font(.headline)
            Button("Start training") { training.begin(workout: workout) }
                .tint(.green)
            Text(training.config.leftHanded ? "Wear the Watch on your left arm: the arm with the racket."
                                            : "Wear the Watch on your right arm: the arm with the racket.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(link.status).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var live: some View {
        VStack(spacing: 6) {
            HStack {
                if let start = training.start {
                    Text(start, style: .timer).monospacedDigit()
                }
                Spacer()
                if workout.heartRate > 0 {
                    Label { Text(verbatim: "\(Int(workout.heartRate))") } icon: { Image(systemName: "heart.fill") }
                        .foregroundStyle(.red)
                }
            }
            .font(.system(size: 15, weight: .semibold))

            if let drill = training.drill {
                Text(verbatim: drill.title).font(.system(size: 15, weight: .semibold))
                Text(verbatim: "\(training.drillCount)/\(training.drillGoal)")
                    .font(.system(size: 44, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color.ventanaGold)
                Button("Stop drill") { training.stopDrill() }
            } else {
                Text(verbatim: "\(training.count)")
                    .font(.system(size: 48, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.5)
                if let last = training.last {
                    Text(verbatim: last.kind.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.ventanaGold)
                } else {
                    Text(training.motionAvailable ? "strokes" : "No motion sensor")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                Button { training.mark(good: true) } label: { Image(systemName: "hand.thumbsup.fill") }
                    .tint(.green)
                    .accessibilityLabel(Text("Mark as good"))
                Button { training.mark(good: false) } label: { Image(systemName: "hand.thumbsdown.fill") }
                    .tint(.orange)
                    .accessibilityLabel(Text("Mark as needs work"))
            }
            if training.drill == nil {
                Button("Start drill") { showDrills = true }
            }
            Button("Stop training") { askStop = true }
                .tint(.red)
            Text(link.status).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

private struct DrillPicker: View {
    @ObservedObject var training: TrainingManager
    @Environment(\.dismiss) private var dismiss
    @State private var goal = 20

    var body: some View {
        List {
            Stepper(value: $goal, in: 5...100, step: 5) {
                Text(verbatim: "\(goal)×").font(.headline)
            }
            ForEach(StrokeKind.allCases) { kind in
                Button(kind.title) {
                    training.startDrill(kind, goal: goal)
                    dismiss()
                }
            }
        }
        .navigationTitle("Drill")
    }
}
