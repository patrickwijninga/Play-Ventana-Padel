import SwiftUI
import AVKit
import AVFoundation

struct PhoneView: View {
    @StateObject private var model = MatchModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(recorder: model.recorder).ignoresSafeArea()
            Overlay(model: model, recorder: model.recorder, link: model.link, bookings: model.bookings, training: model.training)
        }
        .task { await model.recorder.setup() }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }   // scherm blijft aan
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.shutdown()
        }
        .fullScreenCover(item: $model.replay) { replay in
            ReplayView(title: "VAR", angles: [(name: "", url: replay.url)]) { model.closeReplay() }
        }
        .statusBarHidden()
    }
}

private struct Overlay: View {
    @ObservedObject var model: MatchModel
    @ObservedObject var recorder: CameraRecorder
    @ObservedObject var link: WatchLink
    @ObservedObject var bookings: BookingFinder
    @ObservedObject var training: TrainingModel
    @State private var showClips = false
    @State private var showTraining = false
    @AppStorage("training.on") private var trainingOn = true
    @AppStorage("feature.var") private var varOn = true
    @AppStorage("feature.dim") private var dimOn = true
    @State private var showBooking = false
    @AppStorage("ventana.calendar") private var useCalendar = false
    @State private var showMatches = false
    @State private var showSettings = false
    @AppStorage("ventana.names.us") private var usName = ""
    @AppStorage("ventana.names.them") private var themName = ""
    @AppStorage("ventana.antiflicker") private var antiFlicker = false
    @State private var dimmed = false
    @State private var lastTouch = Date()
    @State private var savedBrightness: CGFloat?

    /// Na zoveel seconden zonder aanraking gaat het scherm op zwart (scheelt warmte en accu).
    private let dimAfter: TimeInterval = 30

    var body: some View {
        ZStack {
            controls
                .padding()
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { lastTouch = Date() })
            if dimmed {
                dimView
            }
        }
        .sheet(isPresented: $showClips) { ClipsView(model: model) }
        .sheet(isPresented: $showMatches) { MatchesView(model: model) }
        .sheet(isPresented: $showBooking) {
            if let booking = bookings.booking { BookingPlayersView(booking: booking) }
        }
        .task(id: useCalendar) {
            // Elke minuut kijken of er een padelafspraak is (nu of zo meteen).
            while !Task.isCancelled {
                bookings.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        // Bij het sluiten de instellingen naar de Watch sturen.
        .sheet(isPresented: $showSettings, onDismiss: { model.sendNames() }) { DeviceSettingsView() }
        .sheet(isPresented: $showTraining, onDismiss: { model.sendNames() }) { TrainingHomeView(training: training) }
        .onAppear { model.sendNames() }
        .onChange(of: usName) { _, _ in model.sendNames() }
        .onChange(of: themName) { _, _ in model.sendNames() }
        .onChange(of: antiFlicker) { _, _ in recorder.refreshExposure() }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            if dimOn, recorder.isRecording, !dimmed, !showTraining, !showClips, !showMatches, !showSettings, !showBooking, Date().timeIntervalSince(lastTouch) > dimAfter {
                setDimmed(true)
            }
        }
        .onChange(of: recorder.isRecording) { _, recording in
            lastTouch = Date()
            if !recording { setDimmed(false) }
        }
    }

    // Zwart scherm met alleen het hoognodige. Tik om terug te gaan.
    private var dimView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 6) {
                Text(recorder.interrupted ? "⚠️ Recording interrupted" : "● Buffer running")
                    .foregroundStyle(recorder.interrupted ? .orange : .red)
                if let active = training.active {
                    Text("Training · \(active.strokes.count) strokes")
                } else {
                    Text(link.score).monospacedDigit()
                }
                if !model.status.isEmpty { Text(model.status) }
                if !recorder.message.isEmpty { Text(recorder.message).foregroundStyle(.yellow) }
                Text("Tap to open").font(.caption2).padding(.top, 8)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.gray)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            lastTouch = Date()
            setDimmed(false)
        }
    }

    private func setDimmed(_ on: Bool) {
        guard on != dimmed else { return }
        dimmed = on
        guard let screen = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.screen else { return }
        if on {
            savedBrightness = screen.brightness
            screen.brightness = 0.05
        } else if let b = savedBrightness {
            screen.brightness = b
            savedBrightness = nil
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            topBar
            Spacer()
            toasts
            if let active = training.active { trainingCard(active) }
            if let booking = bookings.booking {
                bookingCard(booking)
            }
            dock
        }
    }

    // Bovenbalk: logo, opnamestatus, lens, Watch, iPad en de stand.
    private var topBar: some View {
        HStack(spacing: 10) {
            VentanaMark()
                .frame(width: 30, height: 19)
                .foregroundStyle(.white)
            recordingBadge
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                Text(recorder.lensLabel)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                Image(systemName: link.watchConnected ? "applewatch" : "applewatch.slash")
                    .foregroundStyle(link.watchConnected ? Color.ventanaGold : .white.opacity(0.4))
                PeerBadge(peers: model.peers)
            }
            .font(.system(size: 15, weight: .semibold))
            scorePill
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
    }

    @ViewBuilder private var recordingBadge: some View {
        if recorder.isRecording {
            HStack(spacing: 5) {
                Circle()
                    .fill(recorder.interrupted ? Color.orange : Color.red)
                    .frame(width: 8, height: 8)
                (recorder.interrupted ? Text("Interrupted") : Text(verbatim: "REC"))
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .foregroundStyle(recorder.interrupted ? Color.orange : Color.red)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background((recorder.interrupted ? Color.orange : Color.red).opacity(0.15), in: Capsule())
        }
    }

    private var scorePill: some View {
        Text(link.board?.setsLine.isEmpty == false ? link.board!.setsLine : link.score)
            .font(.system(size: 14, weight: .bold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(.black)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.ventanaGold, in: Capsule())
    }

    @ViewBuilder private var toasts: some View {
        if !model.status.isEmpty {
            Text(model.status)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
        if !recorder.message.isEmpty {
            Text(recorder.message)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.ventanaGold)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
        }
    }

    /// Er loopt een training: tijd en slagen. Tik voor meer.
    private func trainingCard(_ active: TrainingSession) -> some View {
        Button { showTraining = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "figure.tennis").foregroundStyle(Color.ventanaGold)
                Text(active.start, style: .timer).monospacedDigit()
                Text("\(active.strokes.count) strokes")
                if let hr = active.heart.last { Label("\(Int(hr.bpm))", systemImage: "heart.fill").foregroundStyle(.red) }
            }
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    /// Afspraak uit de agenda: waar, hoe laat en met wie. Tik om de teams te kiezen.
    private func bookingCard(_ booking: Booking) -> some View {
        Button { showBooking = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "calendar")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.ventanaGold)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: booking.place)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    Text(verbatim: booking.start.formatted(date: .omitted, time: .shortened) + " – "
                         + booking.end.formatted(date: .omitted, time: .shortened)
                         + (booking.players.isEmpty ? "" : " · " + booking.players.joined(separator: ", ")))
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "person.2.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
            .frame(maxWidth: 520)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Choose the teams"))
    }

    // Onderbalk: clips links, VAR · opnemen · ⭐ in het midden, statistiek en instellingen rechts.
    // Alleen iconen, zodat het in staand en liggend beeld past.
    private var dock: some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(spacing: 8) {
                DockIcon(systemName: "film.stack", badge: model.clips.isEmpty ? nil : "\(model.clips.count)", small: trainingOn) {
                    showClips = true
                }
                .accessibilityLabel(Text("Rallies"))
                if trainingOn {
                    DockIcon(systemName: "figure.tennis", small: true) { showTraining = true }
                        .accessibilityLabel(Text("Training"))
                }
            }
            Spacer(minLength: 8)

            HStack(spacing: 18) {
                if varOn { Button { model.trigger("var") } label: {
                    Text(verbatim: "VAR")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Color.ventanaViolet.opacity(0.9)))
                }
                .disabled(!recorder.isRecording)
                .opacity(recorder.isRecording ? 1 : 0.4)
                }

                RecordButton(recording: recorder.isRecording) { model.toggleRecording() }

                Button { model.trigger("highlight") } label: {
                    Image(systemName: "star.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Color.ventanaGold))
                }
                .disabled(!recorder.isRecording)
                .opacity(recorder.isRecording ? 1 : 0.4)
                .accessibilityLabel(Text("Save rally"))
            }

            Spacer(minLength: 8)
            VStack(spacing: 8) {
                DockIcon(systemName: "chart.bar.xaxis", small: true) { showMatches = true }
                    .accessibilityLabel(Text("Matches"))
                DockIcon(systemName: "gearshape", small: true) { showSettings = true }
                    .accessibilityLabel(Text("Settings"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 32, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .frame(maxWidth: 520)
        .buttonStyle(.plain)
    }
}

/// Ronde opnameknop zoals in de Camera-app: ring met rode stip, vierkantje tijdens opnemen.
private struct RecordButton: View {
    let recording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4)
                RoundedRectangle(cornerRadius: recording ? 7 : 30, style: .continuous)
                    .fill(Color.red)
                    .frame(width: recording ? 28 : 58, height: recording ? 28 : 58)
            }
            .frame(width: 72, height: 72)
            .animation(.spring(duration: 0.3), value: recording)
        }
        .accessibilityLabel(recording ? Text("Stop") : Text("Start"))
    }
}

/// Klein rond icoon in de onderbalk, eventueel met een getal.
private struct DockIcon: View {
    let systemName: String
    var badge: String? = nil
    var small = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: small ? 15 : 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: small ? 38 : 48, height: small ? 38 : 48)
                .background(Circle().fill(.white.opacity(0.12)))
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(verbatim: badge)
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.ventanaGold))
                            .offset(x: 6, y: -4)
                    }
                }
        }
    }
}

// MARK: - Huisstijl (zoals playventana.nl)

extension Color {
    static let ventanaGold = Color(red: 0xF5 / 255, green: 0xC5 / 255, blue: 0x42 / 255)
    static let ventanaViolet = Color(red: 0xA7 / 255, green: 0x8B / 255, blue: 0xFA / 255)
    static let ventanaBackground = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255)
}

/// Het Λ°-teken (Logo/ventana-mark-zwart.svg) als SwiftUI-vorm. Kleur via foregroundStyle.
struct VentanaMark: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width / 178.25, size.height / 112)
            let ox = (size.width - 178.25 * s) / 2
            let oy = (size.height - 112 * s) / 2
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            var lambda = Path()
            lambda.move(to: p(10, 101.75))
            lambda.addLine(to: p(54.238, 28.75))
            lambda.addLine(to: p(65.762, 28.75))
            lambda.addLine(to: p(110, 101.75))
            lambda.addLine(to: p(95, 101.75))
            lambda.addLine(to: p(60, 43.996))
            lambda.addLine(to: p(25, 101.75))
            lambda.closeSubpath()
            ctx.fill(lambda, with: .foreground)
            let r = 16.25 * s
            let ring = Path(ellipseIn: CGRect(x: ox + 148.5 * s - r, y: oy + 29.75 * s - r, width: r * 2, height: r * 2))
            ctx.stroke(ring, with: .foreground, lineWidth: 7 * s)
        }
        .accessibilityHidden(true)
    }
}

struct ClipsView: View {
    @ObservedObject var model: MatchModel

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.clips.reversed(), id: \.self) { url in
                    NavigationLink {
                        ClipPlayer(url: url)
                    } label: {
                        ClipRow(url: url, long: model.isLong(url))
                    }
                    .swipeActions {
                        Button(role: .destructive) { model.delete(url) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Rallies")
            .overlay {
                if model.clips.isEmpty {
                    ContentUnavailableView("No rallies yet", systemImage: "star",
                                           description: Text("Tap ⭐ on your Watch after a great rally."))
                }
            }
        }
    }
}

/// Eén regel in de lijst met rally's: miniatuur, met datum en tijd ernaast.
struct ClipRow: View {
    let url: URL
    var long = false

    var body: some View {
        HStack(spacing: 12) {
            ClipThumbnail(url: url)
                .frame(width: 128)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Rally").fontWeight(.semibold)
                    if long {
                        Text("Long rally")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.25), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                if let date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Miniatuur van een clip (een beeldje uit het midden), met de duur rechtsonder.
struct ClipThumbnail: View {
    let url: URL
    @State private var image: UIImage?
    @State private var seconds: Int?

    private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle().fill(Color.gray.opacity(0.25))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let seconds {
                Text(verbatim: "\(seconds) s")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(4)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) { await load() }
    }

    private func load() async {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration)) ?? .zero
        if duration.seconds.isFinite, duration.seconds > 0 {
            seconds = Int(duration.seconds.rounded())
        }
        if let cached = Self.cache.object(forKey: url as NSURL) {
            image = cached
            return
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let moment = CMTimeMultiplyByFloat64(duration, multiplier: 0.4)
        if let result = try? await generator.image(at: moment) {
            let thumb = UIImage(cgImage: result.image)
            Self.cache.setObject(thumb, forKey: url as NSURL)
            image = thumb
        }
    }
}

struct ClipPlayer: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                player = AVPlayer(url: url)
                player?.play()
            }
            .onDisappear { player?.pause() }
            .toolbar { ShareLink(item: url) }
    }
}

// MARK: - Camerabeeld

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let recorder: CameraRecorder

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = recorder.session
        view.previewLayer.videoGravity = .resizeAspect
        recorder.attach(previewLayer: view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

// MARK: - Wedstrijden en statistieken

struct MatchesView: View {
    @ObservedObject var model: MatchModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !model.matches.isEmpty {
                    Section { MatchTotals(matches: model.matches) }
                }
                ForEach(model.matches.reversed()) { match in
                    NavigationLink {
                        MatchDetailView(model: model, matchID: match.id)
                    } label: {
                        MatchRow(match: match, clipCount: model.clips(for: match).count)
                    }
                    .swipeActions {
                        Button(role: .destructive) { model.deleteMatch(match) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Matches")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    if let csv = model.exportCSV() {
                        ShareLink(item: csv) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel(Text("Export"))
                    }
                }
            }
            .overlay {
                if model.matches.isEmpty {
                    ContentUnavailableView("No matches yet", systemImage: "sportscourt",
                                           description: Text("Tap Start match on your Watch and keep score."))
                }
            }
        }
    }
}

/// Teamnamen voor op het scherm, met "Wij"/"Zij" als er niets is ingevuld.
private func teamNames(_ names: [String]) -> [String] {
    [0, 1].map { i in
        let n = i < names.count ? names[i].trimmingCharacters(in: .whitespaces) : ""
        return n.isEmpty ? (i == 0 ? String(localized: "Us") : String(localized: "Them")) : n
    }
}

private struct MatchRow: View {
    let match: MatchRecord
    let clipCount: Int

    var body: some View {
        let names = teamNames(match.names)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: "\(names[0]) – \(names[1])").fontWeight(.semibold)
                Spacer()
                if let winner = match.board?.winner {
                    (winner == 0 ? Text("Won") : Text("Lost"))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(winner == 0 ? .green : .secondary)
                }
            }
            HStack(spacing: 10) {
                Text(match.start.formatted(date: .abbreviated, time: .shortened))
                if let place = match.place {
                    Text(verbatim: place).lineLimit(1)
                }
                if let line = match.board?.setsLine, !line.isEmpty {
                    Text(verbatim: line).monospacedDigit()
                }
                if clipCount > 0 {
                    Label("\(clipCount)", systemImage: "film")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct MatchDetailView: View {
    @ObservedObject var model: MatchModel
    let matchID: String
    @State private var reel: URL?
    @State private var making = false
    @State private var error: String?
    @State private var fullVideo: URL?
    @State private var exporting = false
    @State private var copied = false

    private var match: MatchRecord? { model.matches.first { $0.id == matchID } }

    var body: some View {
        Group {
            if let match {
                content(match)
            } else {
                ContentUnavailableView("Match deleted", systemImage: "trash")
            }
        }
        .navigationTitle("Match")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ match: MatchRecord) -> some View {
        let stats = MatchStats(match)
        let names = teamNames(match.names)
        let clips = model.clips(for: match)
        return List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: names[0]).fontWeight(match.board?.winner == 0 ? .bold : .regular)
                        Text(verbatim: names[1]).fontWeight(match.board?.winner == 1 ? .bold : .regular)
                    }
                    Spacer()
                    if let board = match.board {
                        ForEach(Array((board.sets + (board.winner == nil ? [board.games] : [])).enumerated()),
                                id: \.offset) { _, set in
                            VStack(spacing: 4) {
                                Text(verbatim: "\(set[0])").fontWeight(set[0] > set[1] ? .bold : .regular)
                                Text(verbatim: "\(set[1])").fontWeight(set[1] > set[0] ? .bold : .regular)
                            }
                            .monospacedDigit()
                            .frame(minWidth: 22)
                        }
                    }
                }
                .font(.title3)
                Text(match.start.formatted(date: .complete, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                if let place = match.place {
                    Label { Text(verbatim: place) } icon: { Image(systemName: "mappin.and.ellipse") }
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let players = match.players, !players.isEmpty {
                    Label { Text(verbatim: players.joined(separator: ", ")) } icon: { Image(systemName: "person.2") }
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Statistics") {
                StatRow(title: "Points won", left: "\(stats.pointsWon[0])", right: "\(stats.pointsWon[1])",
                        names: names)
                StatRow(title: "Break points", left: chance(stats.breakPoints[0]), right: chance(stats.breakPoints[1]),
                        names: names)
                StatRow(title: "Set points", left: chance(stats.setPoints[0]), right: chance(stats.setPoints[1]),
                        names: names)
                StatRow(title: "Match points", left: chance(stats.matchPoints[0]), right: chance(stats.matchPoints[1]),
                        names: names)
                StatRow(title: "Longest streak", left: "\(stats.longestStreak[0])", right: "\(stats.longestStreak[1])",
                        names: names)
                if let d = stats.duration {
                    LabeledContent("Duration", value: duration(d))
                }
                if let a = stats.averagePoint {
                    LabeledContent("Time per point (avg.)", value: "\(Int(a.rounded())) s")
                }
                if let l = stats.longestPoint {
                    LabeledContent("Time per point (longest)", value: "\(Int(l.rounded())) s")
                }
            }

            Section {
                if let reel {
                    ShareLink(item: reel) {
                        Label("Share highlight film", systemImage: "square.and.arrow.up")
                    }
                    NavigationLink {
                        ClipPlayer(url: reel)
                    } label: {
                        Label("Watch highlight film", systemImage: "play.rectangle")
                    }
                } else {
                    Button {
                        Task { await makeReel(match) }
                    } label: {
                        HStack {
                            Label("Make highlight film", systemImage: "film.stack")
                            if making { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(clips.isEmpty || making)
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Highlights")
            } footer: {
                clips.isEmpty ? Text("No saved rallies in this match.")
                              : Text("All rallies of this match in one video, also saved to Photos.")
            }

            if fullVideo != nil || model.hasFullFootage(match) {
                Section {
                    if let fullVideo {
                        ShareLink(item: fullVideo) {
                            Label("Share whole match", systemImage: "square.and.arrow.up")
                        }
                        NavigationLink {
                            ClipPlayer(url: fullVideo)
                        } label: {
                            Label("Watch whole match", systemImage: "play.rectangle")
                        }
                    } else {
                        Button {
                            Task { await exportFull(match) }
                        } label: {
                            HStack {
                                Label("Save whole match", systemImage: "film")
                                if exporting { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(exporting)
                    }
                    if let chapters = model.chapters(for: match) {
                        Button {
                            UIPasteboard.general.string = chapters
                            copied = true
                        } label: {
                            copied ? Label("Chapters copied", systemImage: "checkmark")
                                   : Label("Copy YouTube chapters", systemImage: "list.bullet")
                        }
                    }
                } header: {
                    Text("Whole match")
                } footer: {
                    Text("The whole match with the score in view, also saved to Photos. Saving takes a few minutes; keep Ventana open. Paste the chapters into the YouTube description.")
                }
            }

            if !clips.isEmpty {
                Section("Rallies") {
                    ForEach(clips, id: \.self) { url in
                        NavigationLink {
                            ClipPlayer(url: url)
                        } label: {
                            ClipRow(url: url, long: model.isLong(url))
                        }
                    }
                }
            }
        }
    }

    private func chance(_ c: MatchStats.Chance) -> String {
        c.total == 0 ? "–" : "\(c.won)/\(c.total)"
    }

    private func duration(_ t: TimeInterval) -> String {
        let minutes = Int(t / 60)
        return minutes >= 60 ? String(format: "%d:%02d h", minutes / 60, minutes % 60) : "\(minutes) min"
    }

    private func exportFull(_ match: MatchRecord) async {
        exporting = true
        error = nil
        defer { exporting = false }
        do {
            fullVideo = try await model.exportFullMatch(match)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func makeReel(_ match: MatchRecord) async {
        making = true
        error = nil
        defer { making = false }
        do {
            reel = try await model.makeReel(for: match)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct StatRow: View {
    let title: LocalizedStringKey
    let left: String
    let right: String
    let names: [String]

    var body: some View {
        HStack {
            Text(verbatim: left).monospacedDigit().fontWeight(.semibold).frame(width: 56, alignment: .leading)
            Spacer()
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: right).monospacedDigit().fontWeight(.semibold).frame(width: 56, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Teams kiezen uit de agendaspelers

/// Spelers uit de agenda: tik per speler op Wij of Zij. De voornamen worden de teamnamen.
struct BookingPlayersView: View {
    let booking: Booking
    @AppStorage("ventana.names.us") private var usName = ""
    @AppStorage("ventana.names.them") private var themName = ""
    @Environment(\.dismiss) private var dismiss
    @State private var team: [Int] = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Place") { Text(verbatim: booking.place) }
                    LabeledContent("Time") {
                        Text(verbatim: booking.start.formatted(date: .omitted, time: .shortened) + " – "
                             + booking.end.formatted(date: .omitted, time: .shortened))
                    }
                }
                if booking.players.isEmpty {
                    Section {
                        Text("No players in this booking. Fill in the names under Settings › Players.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        ForEach(booking.players.indices, id: \.self) { i in
                            HStack {
                                Text(verbatim: booking.players[i])
                                Spacer()
                                Picker(selection: binding(i)) {
                                    Text("Us").tag(0)
                                    Text("Them").tag(1)
                                } label: { EmptyView() }
                                .pickerStyle(.segmented)
                                .frame(width: 120)
                            }
                        }
                    } header: {
                        Text("Who plays with whom?")
                    } footer: {
                        Text(verbatim: preview)
                    }
                }
            }
            .navigationTitle(booking.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") { apply(); dismiss() }
                        .disabled(booking.players.isEmpty)
                }
            }
            .onAppear {
                // Standaard: de eerste twee spelers samen (meestal jij en je maat).
                team = booking.players.indices.map { $0 < 2 ? 0 : 1 }
            }
        }
    }

    private func binding(_ i: Int) -> Binding<Int> {
        Binding(get: { i < team.count ? team[i] : 0 },
                set: { if i < team.count { team[i] = $0 } })
    }

    private func names(_ side: Int) -> String {
        booking.players.indices.filter { i in i < team.count && team[i] == side }
            .map { booking.players[$0].split(separator: " ").first.map(String.init)?.capitalized ?? booking.players[$0] }
            .joined(separator: " & ")
    }

    private var preview: String { "\(names(0)) – \(names(1))" }

    /// Spelers in de spelerslijst zetten (nieuw of bestaand) en per team links/rechts opstellen.
    /// Zonder spelers in de lijst: alleen de voornamen als teamnamen, zoals vroeger.
    private func apply() {
        let store = PlayerStore.shared
        var slots: [UUID?] = [nil, nil, nil, nil]
        var count = [0, 0]
        for i in booking.players.indices where i < team.count {
            let side = team[i]
            guard count[side] < 2, let player = store.add(name: booking.players[i]) else { continue }
            slots[side * 2 + count[side]] = player.id
            count[side] += 1
        }
        if slots.contains(where: { $0 != nil }) {
            store.setLineup(slots)
        } else {
            usName = names(0)
            themName = names(1)
        }
    }
}

// MARK: - Totalen over alle wedstrijden

private struct MatchTotals: View {
    let matches: [MatchRecord]

    var body: some View {
        let played = matches.filter { !$0.points.isEmpty }
        let won = played.filter { $0.board?.winner == 0 }.count
        let lost = played.filter { $0.board?.winner == 1 }.count
        let sets = played.compactMap { $0.board?.sets }.flatMap { $0 }
        let setsWon = sets.filter { $0[0] > $0[1] }.count
        let pointsWon = played.flatMap(\.points).filter { $0.team == 0 }.count
        let points = played.flatMap(\.points).count
        HStack {
            total("\(played.count)", Text("Played"))
            total("\(won)–\(lost)", Text("Won–lost"))
            total("\(setsWon)/\(sets.count)", Text("Sets won"))
            total(points == 0 ? "–" : "\(Int((Double(pointsWon) / Double(points) * 100).rounded()))%", Text("Points won"))
        }
    }

    private func total(_ value: String, _ label: Text) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.ventanaGold)
            label.font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
