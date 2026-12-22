import AVKit
import Charts
import SwiftUI

// MARK: - Overzicht

/// Startscherm voor training: beginnen, live meekijken, eerdere trainingen en voortgang.
struct TrainingHomeView: View {
    @ObservedObject var training: TrainingModel
    @Environment(\.dismiss) private var dismiss
    @State private var toDelete: TrainingSession?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let active = training.active {
                        LiveTraining(session: active) { training.stop() }
                    } else {
                        Button { training.start() } label: {
                            Label("Start training", systemImage: "figure.tennis")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(.black)
                        .disabled(training.savingVideo)
                    }
                    if !training.status.isEmpty {
                        Text(training.status).font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    if training.active == nil {
                        Text("Wear the Watch on the arm with the racket. Otherwise it can't recognise your strokes.")
                    }
                }

                if finished.count >= 2 {
                    Section("Progress") { ProgressChart(sessions: finished) }
                }

                Section {
                    ForEach(finished.reversed()) { s in
                        NavigationLink { TrainingDetailView(training: training, id: s.id) } label: { TrainingRow(session: s) }
                            .swipeActions {
                                Button(role: .destructive) { toDelete = s } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                } header: {
                    if !finished.isEmpty { Text("Trainings") }
                }

                Section {
                    NavigationLink { TrainingSettingsView(training: training) } label: {
                        Label("Training settings", systemImage: "switch.2")
                    }
                }
            }
            .navigationTitle("Training")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Delete this training and its video?",
                                isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let toDelete { training.delete(toDelete.id) }
                    toDelete = nil
                }
            }
        }
    }

    private var finished: [TrainingSession] { training.sessions.filter { $0.id != training.activeID } }
}

private struct LiveTraining: View {
    let session: TrainingSession
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(session.start, style: .timer)
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .monospacedDigit()
            HStack {
                Figure(value: "\(session.strokes.count)", label: Text("Strokes"))
                Figure(value: session.heart.last.map { "\(Int($0.bpm))" } ?? "–", label: Text("Heart rate"))
                Figure(value: session.strokes.last?.kind.title ?? "–", label: Text("Last stroke"))
            }
            Button(role: .destructive, action: stop) {
                Label("Stop training", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding(.vertical, 6)
    }
}

private struct Figure: View {
    let value: String
    let label: Text

    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(Color.ventanaGold)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            label.font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct TrainingRow: View {
    let session: TrainingSession

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(session.start.formatted(date: .abbreviated, time: .shortened)).fontWeight(.semibold)
            HStack(spacing: 10) {
                Text("\(Int(session.duration / 60)) min")
                Text("\(session.strokes.count) strokes")
                if !session.parts.isEmpty { Image(systemName: "film") }
                if session.analysis != nil { Image(systemName: "figure.stand") }
                if let place = session.place { Text(verbatim: place).lineLimit(1) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Voortgang over de laatste trainingen, voor één type slag tegelijk.
private struct ProgressChart: View {
    let sessions: [TrainingSession]
    @State private var kind: StrokeKind = .forehand

    private struct Entry: Identifiable { let id: String; let date: Date; let speed: Double }

    var body: some View {
        let entries = sessions.suffix(20).compactMap { s -> Entry? in
            let speeds = s.strokes.filter { $0.kind == kind }.map(\.speed)
            guard speeds.count >= 5, let mean = TrainingStats.mean(speeds) else { return nil }
            return Entry(id: s.id, date: s.start, speed: mean)
        }
        VStack(alignment: .leading, spacing: 8) {
            Picker("Stroke", selection: $kind) {
                ForEach(StrokeKind.allCases) { Text(verbatim: $0.title).tag($0) }
            }
            if entries.count >= 2 {
                Chart(entries) { e in
                    LineMark(x: .value("Date", e.date), y: .value("km/h", e.speed))
                        .foregroundStyle(Color.ventanaGold)
                    PointMark(x: .value("Date", e.date), y: .value("km/h", e.speed))
                        .foregroundStyle(Color.ventanaGold)
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 150)
                Text("Average swing speed in km/h (estimate)").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Not enough of these strokes yet: at least 5 in two trainings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Eén training

struct TrainingDetailView: View {
    @ObservedObject var training: TrainingModel
    let id: String
    @AppStorage("training.tips") private var showTips = true
    @AppStorage("training.ai") private var useAI = true
    @State private var showSetup = false
    @State private var writing = false
    @State private var askDeleteVideo = false

    private var session: TrainingSession? { training.sessions.first { $0.id == id } }

    var body: some View {
        Group {
            if let session { content(session) } else { ContentUnavailableView("Training deleted", systemImage: "trash") }
        }
        .navigationTitle("Training")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ s: TrainingSession) -> some View {
        let stats = TrainingStats(s)
        return List {
            summary(s, stats)
            if showTips { coach(s) }
            strokes(s, stats)
            analysis(s, stats)
            if s.heart.count >= 5 { Section("Heart rate") { HeartChart(samples: s.heart) } }
            moments(s)
            if !s.parts.isEmpty { video(s) }
        }
        .sheet(isPresented: $showSetup) { AnalysisSetupView(training: training, session: s) }
    }

    private func summary(_ s: TrainingSession, _ stats: TrainingStats) -> some View {
        Section {
            HStack {
                Figure(value: "\(Int(s.duration / 60))", label: Text("Minutes"))
                Figure(value: "\(stats.total)", label: Text("Strokes"))
                Figure(value: stats.averageHeart.map { "\(Int($0))" } ?? "–", label: Text("Avg. heart rate"))
                Figure(value: stats.topSpeed.map { "≈\(Int($0))" } ?? "–", label: Text("Top km/h"))
            }
            if let kcal = s.kcal, kcal >= 1 { LabeledContent("Energy", value: "\(Int(kcal)) kcal") }
            if let m = s.meters, m >= 50 { LabeledContent("Distance", value: String(format: "%.1f km", m / 1000)) }
            if let p = stats.perMinute { LabeledContent("Strokes per minute", value: String(format: "%.1f", p)) }
        } header: {
            Text(s.start.formatted(date: .complete, time: .shortened))
        }
    }

    @ViewBuilder private func coach(_ s: TrainingSession) -> some View {
        let earlier = training.sessions.filter { $0.start < s.start }
        let tips = TrainingCoach.tips(for: s, earlier: earlier)
        Section {
            if let text = s.coachText { Text(verbatim: text) }
            ForEach(tips) { tip in
                Label { Text(verbatim: tip.text) } icon: {
                    Image(systemName: tip.good ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .foregroundStyle(tip.good ? Color.green : Color.orange)
                }
                .font(.subheadline)
            }
            if tips.isEmpty && s.coachText == nil {
                Text("Not enough measurements for tips yet. Analyse the video, or train a bit longer.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if useAI, TrainingCoach.aiAvailable, !s.strokes.isEmpty {
                Button {
                    writing = true
                    Task { await training.writeCoach(id); writing = false }
                } label: {
                    HStack {
                        Label(s.coachText == nil ? "Write a report" : "Write a new report", systemImage: "sparkles")
                        if writing { Spacer(); ProgressView() }
                    }
                }
                .disabled(writing)
            }
        } header: {
            Text("Coach")
        } footer: {
            if s.coachText != nil { Text("The report is written by AI on your iPhone and can be wrong.") }
        }
    }

    @ViewBuilder private func strokes(_ s: TrainingSession, _ stats: TrainingStats) -> some View {
        Section {
            if stats.perKind.isEmpty {
                Text("No strokes recorded. Was the Watch app running, on the arm with the racket?")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(stats.perKind, id: \.kind) { item in
                NavigationLink {
                    StrokeListView(training: training, id: id, kind: item.kind)
                } label: {
                    HStack {
                        Text(verbatim: item.kind.title)
                        Spacer()
                        Text(verbatim: "≈\(Int(item.speed)) km/h").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: "\(item.count)").monospacedDigit().fontWeight(.semibold)
                            .frame(minWidth: 36, alignment: .trailing)
                    }
                }
            }
            ForEach(s.drills) { d in
                LabeledContent {
                    Text(verbatim: "\(d.done)/\(d.goal)").monospacedDigit()
                } label: {
                    Label { Text("Drill: \(d.kind.title)") } icon: { Image(systemName: "target") }
                }
            }
        } header: {
            Text("Strokes")
        } footer: {
            if !stats.perKind.isEmpty {
                Text("Type and speed are estimates from your wrist. Correct a stroke if the type is wrong: Ventana learns from it.")
            }
        }
    }

    @ViewBuilder private func analysis(_ s: TrainingSession, _ stats: TrainingStats) -> some View {
        Section {
            if training.analyzingID == id {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: training.progress ?? 0)
                    Text("Watching the video… Keep Ventana open, preferably on a charger.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel) { training.cancelAnalysis() }.buttonStyle(.borderless)
                }
            } else if !s.parts.isEmpty {
                Button { showSetup = true } label: {
                    Label(s.analysis == nil ? "Analyse posture and position" : "Analyse again",
                          systemImage: "figure.stand.line.dotted.figure.stand")
                }
                .disabled(training.analyzingID != nil || training.isActive)
            } else if s.analysis == nil {
                Text("No video of this training, so posture and position can't be analysed.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let a = s.analysis {
                if let zones = stats.zones {
                    Heatmap(samples: a.positions).frame(maxWidth: 260).frame(maxWidth: .infinity)
                    ForEach(CourtZone.allCases, id: \.self) { z in
                        LabeledContent(z.title, value: "\(Int((zones[z.rawValue] * 100).rounded()))%")
                    }
                }
                if let knee = stats.knee { LabeledContent("Typical knee angle", value: "\(Int(knee))°") }
                let seen = s.strokes.filter { $0.posture != nil }.count
                if seen > 0 { LabeledContent("Strokes with posture", value: "\(seen)/\(s.strokes.count)") }
                if a.framesChecked > 0 {
                    LabeledContent("You recognised in", value: "\(a.framesFound * 100 / a.framesChecked)%")
                }
            }
        } header: {
            Text("Posture and position")
        } footer: {
            if let a = s.analysis, a.framesChecked > 0, a.framesFound * 2 < a.framesChecked {
                Text("You were recognised in less than half of the images, so these numbers are not reliable. Put the camera closer, or wear a shirt in a different colour from the others.")
            } else if s.analysis != nil {
                Text("Angles come from a flat image, so compare them with your own earlier strokes, not with exact norms.")
            }
        }
    }

    @ViewBuilder private func moments(_ s: TrainingSession) -> some View {
        if !s.marks.isEmpty {
            Section("Marked moments") {
                ForEach(s.marks) { m in
                    NavigationLink {
                        // Je markeert ná de slag: vooral terugkijken dus.
                        RangePlayer(session: s, ranges: [(m.time.addingTimeInterval(-10), m.time.addingTimeInterval(2))],
                                    title: m.good ? "Good moment" : "Needs work")
                    } label: {
                        Label {
                            Text(m.time.formatted(date: .omitted, time: .standard))
                        } icon: {
                            Image(systemName: m.good ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                                .foregroundStyle(m.good ? Color.green : Color.orange)
                        }
                    }
                    .disabled(s.parts.isEmpty)
                }
            }
        }
    }

    private func video(_ s: TrainingSession) -> some View {
        Section {
            NavigationLink {
                RangePlayer(session: s, ranges: s.parts.map { ($0.start, $0.end) }, title: "Whole training")
            } label: { Label("Watch whole training", systemImage: "play.rectangle") }
            Button { Task { await training.saveToPhotos(id) } } label: {
                Label("Save to Photos", systemImage: "square.and.arrow.down")
            }
            Button(role: .destructive) { askDeleteVideo = true } label: {
                Label("Delete video, keep the numbers", systemImage: "trash")
            }
            .confirmationDialog("Delete the video of this training?", isPresented: $askDeleteVideo, titleVisibility: .visible) {
                Button("Delete video", role: .destructive) { training.deleteVideo(id) }
            }
        } header: {
            Text("Video")
        } footer: {
            Text("Takes up \(String(format: "%.1f", training.videoSize(id))) GB.")
        }
    }
}

private struct HeartChart: View {
    let samples: [HeartSample]

    var body: some View {
        // Hooguit zo'n 200 punten tekenen.
        let step = max(1, samples.count / 200)
        let shown = stride(from: 0, to: samples.count, by: step).map { samples[$0] }
        Chart(shown.indices, id: \.self) { i in
            LineMark(x: .value("Time", shown[i].time), y: .value("bpm", shown[i].bpm))
                .foregroundStyle(Color.red)
        }
        .chartYScale(domain: .automatic(includesZero: false))
        .frame(height: 140)
    }
}

/// Waar je stond op je eigen helft, van boven gezien. Het net is bovenaan.
struct Heatmap: View {
    let samples: [CourtSample]

    var body: some View {
        Canvas { ctx, size in
            let n = 10
            var counts = [Int](repeating: 0, count: n * n)
            for s in samples {
                let cx = min(n - 1, max(0, Int(s.x))), cy = min(n - 1, max(0, Int(s.y)))
                counts[cy * n + cx] += 1
            }
            let top = Double(max(counts.max() ?? 1, 1))
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.05, green: 0.25, blue: 0.6)))
            let w = size.width / Double(n), h = size.height / Double(n)
            for i in counts.indices where counts[i] > 0 {
                let rect = CGRect(x: Double(i % n) * w, y: Double(i / n) * h, width: w, height: h)
                ctx.fill(Path(rect), with: .color(Color.ventanaGold.opacity(0.15 + 0.85 * (Double(counts[i]) / top).squareRoot())))
            }
            // Servicelijn op 6,95 m van het net, en de middenlijn.
            var lines = Path()
            let service = size.height * 0.695
            lines.move(to: CGPoint(x: 0, y: service)); lines.addLine(to: CGPoint(x: size.width, y: service))
            lines.move(to: CGPoint(x: size.width / 2, y: 0)); lines.addLine(to: CGPoint(x: size.width / 2, y: service))
            ctx.stroke(lines, with: .color(.white), lineWidth: 1.5)
            var net = Path()
            net.move(to: CGPoint(x: 0, y: 2)); net.addLine(to: CGPoint(x: size.width, y: 2))
            ctx.stroke(net, with: .color(.white), style: StrokeStyle(lineWidth: 4, dash: [4, 2]))
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(Text("Heatmap of your position"))
    }
}

// MARK: - Slagen terugkijken

struct StrokeListView: View {
    @ObservedObject var training: TrainingModel
    let id: String
    let kind: StrokeKind

    var body: some View {
        let session = training.sessions.first { $0.id == id }
        let list = (session?.strokes ?? []).filter { $0.kind == kind }
        List {
            if let session, !session.parts.isEmpty, !list.isEmpty {
                Section {
                    NavigationLink {
                        RangePlayer(session: session, ranges: TrainingVideo.ranges(around: list.map(\.time)), title: "All in a row")
                    } label: { Label("Play all in a row", systemImage: "play.fill") }
                    let fastest = list.sorted { $0.peak > $1.peak }.prefix(5)
                    if list.count > 5 {
                        NavigationLink {
                            RangePlayer(session: session, ranges: TrainingVideo.ranges(around: fastest.map(\.time)), title: "Fastest 5")
                        } label: { Label("Play the fastest 5", systemImage: "hare.fill") }
                    }
                }
            }
            Section {
                ForEach(list) { stroke in
                    NavigationLink {
                        StrokeDetailView(training: training, sessionID: id, strokeID: stroke.id)
                    } label: {
                        HStack {
                            Text(stroke.time.formatted(date: .omitted, time: .standard)).monospacedDigit()
                            if stroke.posture != nil { Image(systemName: "figure.stand").foregroundStyle(.secondary) }
                            if stroke.drill != nil { Image(systemName: "target").foregroundStyle(.secondary) }
                            Spacer()
                            Text(verbatim: "≈\(Int(stroke.speed)) km/h").foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { training.removeStroke(stroke, in: id) } label: {
                            Label("Not a stroke", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle(Text(verbatim: kind.title))
    }
}

struct StrokeDetailView: View {
    @ObservedObject var training: TrainingModel
    let sessionID: String
    let strokeID: UUID
    @State private var image: CGImage?

    var body: some View {
        if let session = training.sessions.first(where: { $0.id == sessionID }),
           let stroke = session.strokes.first(where: { $0.id == strokeID }) {
            List {
                if !session.parts.isEmpty {
                    Section {
                        SlowPlayer(session: session, ranges: TrainingVideo.ranges(around: [stroke.time]), startSlow: true)
                            .listRowInsets(EdgeInsets())
                    }
                }
                Section {
                    Picker("Type", selection: Binding(get: { stroke.kind },
                                                      set: { training.correct(stroke, in: sessionID, to: $0) })) {
                        ForEach(StrokeKind.allCases) { Text(verbatim: $0.title).tag($0) }
                    }
                    LabeledContent("Swing speed (estimate)", value: "\(Int(stroke.speed)) km/h")
                    LabeledContent("Preparation", value: String(format: "%.2f s", stroke.prep))
                    LabeledContent("Shock at contact", value: String(format: "%.1f g", stroke.impact))
                } header: {
                    Text("Watch")
                } footer: {
                    Text("Preparation is the time from standing still to your fastest swing.")
                }
                if let p = stroke.posture {
                    Section("Posture at contact") {
                        if let image { Skeleton(image: image, joints: p.joints) }
                        if let v = p.knee { LabeledContent("Knee", value: "\(Int(v))°") }
                        if let v = p.elbow { LabeledContent("Elbow", value: "\(Int(v))°") }
                        if let v = p.lean { LabeledContent("Lean of your body", value: "\(Int(v))°") }
                        if let v = p.stance { LabeledContent("Feet apart", value: String(format: "%.1f× torso", v)) }
                        if let v = p.contact { LabeledContent("Contact height", value: height(v)) }
                    }
                }
            }
            .navigationTitle(Text(verbatim: stroke.kind.title))
            .task(id: strokeID) {
                if stroke.posture != nil { image = await TrainingAnalyzer.frame(session, at: stroke.time) }
            }
        }
    }

    private func height(_ v: Double) -> String {
        v < 0.3 ? String(localized: "Hip or lower") : v < 0.9 ? String(localized: "Between hip and shoulder")
            : v < 1.4 ? String(localized: "Shoulder") : String(localized: "Above the head")
    }
}

/// Beeldje met het herkende skelet erover, ingezoomd op de speler.
private struct Skeleton: View {
    let image: CGImage
    let joints: [String: [Double]]

    var body: some View {
        let xs = joints.values.map { $0[0] }, ys = joints.values.map { $0[1] }
        let iw = Double(image.width), ih = Double(image.height)
        let midX = ((xs.min() ?? 0) + (xs.max() ?? 1)) / 2 * iw, midY = ((ys.min() ?? 0) + (ys.max() ?? 1)) / 2 * ih
        let side = min(min(iw, ih), max(((ys.max() ?? 1) - (ys.min() ?? 0)) * ih, ((xs.max() ?? 1) - (xs.min() ?? 0)) * iw) * 1.5)
        let crop = CGRect(x: min(max(0, midX - side / 2), iw - side), y: min(max(0, midY - side / 2), ih - side),
                          width: side, height: side)
        Canvas { ctx, size in
            if let part = image.cropping(to: crop) {
                ctx.draw(Image(decorative: part, scale: 1), in: CGRect(origin: .zero, size: size))
            }
            func point(_ name: String) -> CGPoint? {
                guard let j = joints[name] else { return nil }
                return CGPoint(x: (j[0] * iw - crop.minX) / side * size.width, y: (j[1] * ih - crop.minY) / side * size.height)
            }
            for (a, b) in TrainingAnalyzer.bones {
                guard let p = point(a), let q = point(b) else { continue }
                var path = Path()
                path.move(to: p)
                path.addLine(to: q)
                ctx.stroke(path, with: .color(.ventanaGold), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
            for name in joints.keys {
                if let p = point(name) {
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(.white))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Speler met slow motion

struct RangePlayer: View {
    let session: TrainingSession
    let ranges: [(Date, Date)]
    let title: LocalizedStringKey
    @State private var file: URL?
    @State private var exporting = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 14) {
            SlowPlayer(session: session, ranges: ranges, startSlow: false)
            // Een hele training delen gaat via "Bewaar in Foto's"; hier alleen kortere stukken.
            if ranges.reduce(0.0, { $0 + $1.1.timeIntervalSince($1.0) }) < 600 {
                if let file {
                    ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }
                } else {
                    Button {
                        exporting = true
                        Task {
                            do { file = try await TrainingVideo.export(session, ranges: ranges, name: "Ventana training") }
                            catch { self.error = error.localizedDescription }
                            exporting = false
                        }
                    } label: {
                        if exporting { ProgressView() } else { Label("Make video to share", systemImage: "square.and.arrow.up") }
                    }
                    .disabled(exporting)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            Spacer(minLength: 0)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SlowPlayer: View {
    let session: TrainingSession
    let ranges: [(Date, Date)]
    let startSlow: Bool
    @State private var player: AVPlayer?
    @State private var missing = false
    @State private var rate: Float = 1

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black
                if let player { VideoPlayer(player: player) }
                else if missing { Text("No video of this moment").foregroundStyle(.secondary) }
                else { ProgressView() }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            Picker("Speed", selection: $rate) {
                Text(verbatim: "1×").tag(Float(1))
                Text(verbatim: "½×").tag(Float(0.5))
                Text(verbatim: "¼×").tag(Float(0.25))
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .task {
            guard player == nil else { return }
            if startSlow { rate = 0.25 }
            guard let comp = await TrainingVideo.composition(session, ranges: ranges) else { missing = true; return }
            let p = AVPlayer(playerItem: AVPlayerItem(asset: comp))
            p.defaultRate = rate
            player = p
            p.play()
        }
        .onChange(of: rate) { _, new in
            player?.defaultRate = new
            if let player, player.timeControlStatus != .paused { player.rate = new }
        }
        .onDisappear { player?.pause() }
    }
}

// MARK: - Aanwijzen voor de analyse

/// Stap 1: tik op jezelf. Stap 2: zet de vier hoeken van je eigen helft goed.
struct AnalysisSetupView: View {
    @ObservedObject var training: TrainingModel
    let session: TrainingSession
    @Environment(\.dismiss) private var dismiss
    @AppStorage("training.position") private var usePosition = true
    @State private var step = 0
    @State private var moment = 0.2
    @State private var image: CGImage?
    @State private var people: [DetectedPerson] = []
    @State private var chosen: UUID?
    @State private var searching = false
    @State private var corners: [[Double]] = [[0.35, 0.4], [0.65, 0.4], [0.85, 0.85], [0.15, 0.85]]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if step == 0 { who } else { court }
                }
                .padding()
            }
            .navigationTitle(step == 0 ? "Who are you?" : "Where is the court?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if step == 0 && usePosition {
                        Button("Next") { step = 1 }.disabled(chosen == nil)
                    } else {
                        Button("Analyse") { begin(withCourt: step == 1) }.disabled(chosen == nil)
                    }
                }
            }
            .task(id: moment) { await loadFrame() }
            .onAppear { if let old = session.setup?.corners, old.count == 4 { corners = old } }
        }
    }

    private var who: some View {
        VStack(spacing: 14) {
            Text("Tap yourself in the image. Ventana follows you by the colour of your shirt.")
                .font(.subheadline).foregroundStyle(.secondary)
            FrameView(image: image) { size in
                ForEach(people) { p in
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(chosen == p.id ? Color.green : Color.ventanaGold, lineWidth: chosen == p.id ? 4 : 2)
                        .background(Color.white.opacity(0.001))
                        .frame(width: max(30, p.box.width * size.width + 12), height: max(40, p.box.height * size.height + 12))
                        .position(x: p.box.midX * size.width, y: p.box.midY * size.height)
                        .onTapGesture { chosen = p.id }
                }
            }
            if searching { ProgressView() }
            else if image != nil && people.isEmpty { Text("Nobody recognised here. Try another moment.").font(.caption) }
            Slider(value: $moment, in: 0...1) { Text("Moment in the video") }
            Text("Move the slider to a moment where you are clearly visible.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var court: some View {
        VStack(spacing: 14) {
            Text("Drag the points to the corners of your own half of the court, on the ground. Left and right are as you stand facing the net.")
                .font(.subheadline).foregroundStyle(.secondary)
            FrameView(image: image, inset: 0.12) { size in
                Path { path in
                    path.addLines(corners.map { CGPoint(x: $0[0] * size.width, y: $0[1] * size.height) })
                    path.closeSubpath()
                }
                .stroke(Color.ventanaGold, lineWidth: 2)
                .allowsHitTesting(false)
                ForEach(0..<4, id: \.self) { i in
                    Text(verbatim: "\(i + 1)")
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(.black)
                        .frame(width: 30, height: 30)
                        .background(Color.ventanaGold, in: Circle())
                        .contentShape(Circle().inset(by: -12))
                        .position(x: corners[i][0] * size.width, y: corners[i][1] * size.height)
                        .gesture(DragGesture(coordinateSpace: .named("frame")).onChanged { g in
                            corners[i] = [min(1.15, max(-0.15, g.location.x / size.width)),
                                          min(1.15, max(-0.15, g.location.y / size.height))]
                        })
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("1 · net, left side")
                Text("2 · net, right side")
                Text("3 · back wall, right")
                Text("4 · back wall, left")
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("A corner may lie outside the image: drag the point to where it would be.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Skip: posture only") { begin(withCourt: false) }
        }
    }

    private func loadFrame() async {
        let length = session.parts.reduce(0) { $0 + $1.duration }
        var rest = moment * length
        guard var part = session.parts.last else { return }
        for p in session.parts {
            if rest <= p.duration { part = p; break }
            rest -= p.duration
        }
        // Even wachten tot de schuif stilstaat.
        try? await Task.sleep(for: .milliseconds(250))
        if Task.isCancelled { return }
        searching = true
        defer { searching = false }
        let time = part.start.addingTimeInterval(min(rest, max(0, part.duration - 0.2)))
        guard let frame = await TrainingAnalyzer.frame(session, at: time), !Task.isCancelled else { return }
        let found = await Task.detached { TrainingAnalyzer.detect(frame) }.value
        if Task.isCancelled { return }
        image = frame
        people = found
        chosen = nil
    }

    private func begin(withCourt: Bool) {
        guard let me = people.first(where: { $0.id == chosen }) else { return }
        training.analyze(session.id, setup: AnalysisSetup(shirt: me.shirt, place: me.center, corners: withCourt ? corners : nil))
        dismiss()
    }
}

/// Beeldje met iets eroverheen. `inset` laat rondom ruimte, voor punten buiten beeld.
private struct FrameView<Content: View>: View {
    let image: CGImage?
    var inset: Double = 0
    @ViewBuilder let content: (CGSize) -> Content

    var body: some View {
        let ratio = image.map { Double($0.width) / Double($0.height) } ?? 16 / 9
        GeometryReader { geo in
            let size = CGSize(width: geo.size.width * (1 - 2 * inset), height: geo.size.height * (1 - 2 * inset))
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height)
                } else {
                    ProgressView().frame(width: size.width, height: size.height)
                }
                content(size)
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "frame")
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .aspectRatio(ratio, contentMode: .fit)
        .background(Color.gray.opacity(0.2))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Schakelaars

struct TrainingSettingsView: View {
    @ObservedObject var training: TrainingModel
    @AppStorage("training.film") private var film = true
    @AppStorage("training.saver") private var saver = false
    @AppStorage("training.photos") private var photos = false
    @AppStorage("training.cleanup") private var cleanup = false
    @AppStorage("training.cleanupdays") private var cleanupDays = 30
    @AppStorage("training.strokes") private var strokes = true
    @AppStorage("training.left") private var left = false
    @AppStorage("training.sensitivity") private var sensitivity = 1
    @AppStorage("training.haptic") private var haptic = false
    @AppStorage("training.learn") private var learn = true
    @AppStorage("training.hr") private var heart = true
    @AppStorage("training.hralert") private var alert = false
    @AppStorage("training.hrlimit") private var limit = 175
    @AppStorage("training.posture") private var posture = true
    @AppStorage("training.position") private var position = true
    @AppStorage("training.tips") private var tips = true
    @AppStorage("training.ai") private var ai = true
    @State private var askReset = false

    var body: some View {
        Form {
            Section {
                Toggle("Film the training", isOn: $film)
                if film {
                    Toggle("Economical filming (30 fps)", isOn: $saver)
                    Toggle("Save to Photos afterwards", isOn: $photos)
                }
                Toggle("Delete old videos automatically", isOn: $cleanup)
                if cleanup {
                    Stepper(value: $cleanupDays, in: 7...180, step: 1) { Text("After \(cleanupDays) days") }
                }
            } header: { Text("Video") } footer: {
                Text("Economical filming uses less battery and storage and keeps the iPhone cooler. Slow motion looks less smooth.")
            }
            Section {
                Toggle("Recognise strokes", isOn: $strokes)
                if strokes {
                    Picker("Racket in", selection: $left) {
                        Text("Right hand").tag(false)
                        Text("Left hand").tag(true)
                    }
                    Picker("Sensitivity", selection: $sensitivity) {
                        Text("Low").tag(0)
                        Text("Normal").tag(1)
                        Text("High").tag(2)
                    }
                    Toggle("Tap on every stroke", isOn: $haptic)
                    Toggle("Learn from my strokes", isOn: $learn)
                    if !training.learner.examples.isEmpty {
                        LabeledContent("Learned examples", value: "\(training.learner.examples.count)")
                        Button("Forget learned examples", role: .destructive) { askReset = true }
                            .confirmationDialog("Forget all learned examples?", isPresented: $askReset, titleVisibility: .visible) {
                                Button("Forget", role: .destructive) { training.resetLearner() }
                            }
                    }
                }
            } header: { Text("Strokes") } footer: {
                Text("Too many strokes counted? Choose Low. Soft volleys missed? Choose High. Ventana learns most from drills: start one on your Watch and hit only that stroke. It starts helping from \(StrokeLearner.needed) examples of at least two types.")
            }
            Section("Heart rate") {
                Toggle("Record heart rate", isOn: $heart)
                if heart {
                    Toggle("Warn on the Watch above a limit", isOn: $alert)
                    if alert { Stepper(value: $limit, in: 120...210, step: 5) { Text("Above \(limit) bpm") } }
                }
            }
            Section {
                Toggle("Posture for every stroke", isOn: $posture)
                Toggle("Position on the court", isOn: $position)
            } header: { Text("Analysis") } footer: {
                Text("Works on the video after the training, on your iPhone. Nothing is sent to the internet.")
            }
            Section {
                Toggle("Tips after the training", isOn: $tips)
                if tips { Toggle("Report written by AI", isOn: $ai) }
            } header: { Text("Coach") } footer: {
                if tips && ai && !TrainingCoach.aiAvailable {
                    Text("The AI report needs Apple Intelligence, which is off or not available on this iPhone. The tips do work.")
                }
            }
        }
        .navigationTitle("Training settings")
    }
}

/// Overzicht van alles wat aan of uit kan.
struct FeaturesView: View {
    @AppStorage("training.on") private var training = true
    @AppStorage("feature.var") private var video = true
    @AppStorage("ventana.long.auto") private var long = true
    @AppStorage("ventana.fullmatch") private var fullMatch = false
    @AppStorage("feature.scoreboard") private var scoreboard = true
    @AppStorage("feature.logo") private var logo = true
    @AppStorage("ventana.calendar") private var calendar = false
    @AppStorage("ventana.antiflicker") private var flicker = false
    @AppStorage("feature.dim") private var dim = true

    var body: some View {
        Form {
            Section("Match") {
                row("VAR", "Watch the last seconds back straight away", $video)
                row("Save long rallies automatically", "Without tapping ⭐", $long)
                row("Film the whole match", "About 10 GB per hour", $fullMatch)
            }
            Section("Training") {
                row("Training mode", "Film, count strokes and analyse", $training)
            }
            Section("In the video") {
                row("Scoreboard", "Score in your clips", $scoreboard)
                row("Ventana logo", "Top right in your clips", $logo)
            }
            Section("iPhone") {
                row("Screen to black", "After 30 seconds while filming; saves battery", $dim)
                row("Prevent LED flicker", "If the lights flicker in your video", $flicker)
                if calendar { row("Read padel bookings from Calendar", "Place, time and players", $calendar) }
            }
        }
        .navigationTitle("Functions")
    }

    private func row(_ title: LocalizedStringKey, _ info: LocalizedStringKey, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(info).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
