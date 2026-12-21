import SwiftUI
import Combine
import Photos
import MultipeerConnectivity

/// Eén vastgelegd moment (⭐ of VAR), met per camera een clip.
struct Moment: Identifiable {
    let id: String
    let kind: Kind
    let date: Date
    var angles: [(name: String, url: URL)]

    enum Kind { case highlight, replay }
}

/// Wat de master van een camera weet.
struct CameraState {
    var recording = false
    var interrupted = false
    var info = ""
    var clips = 0
    var watch = false
}

/// Master-kant (meestal een iPad): bedient de camera's, geeft Watch-gebeurtenissen door
/// van de ene camera aan de andere, en verzamelt de clips van alle hoeken.
@MainActor
final class MasterModel: ObservableObject {
    let peers = PeerLink(role: .master)

    @Published var cameras: [String: CameraState] = [:]
    @Published var score = String(localized: "No score yet")
    @Published var moments: [Moment] = []
    @Published var replay: Moment?
    @Published var waitingForVAR = false

    private var seenIDs: Set<String> = []
    private var bag: Set<AnyCancellable> = []
    private let store: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init() {
        peers.onMessage = { [weak self] message, from in self?.handle(message, from: from) }
        peers.onFile = { [weak self] url, name, from in self?.receive(url, name: name, from: from) }
        // Lijst met camera's verandert: scherm bijwerken.
        peers.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.objectWillChange.send() } }
            .store(in: &bag)
    }

    func shutdown() { peers.stop() }

    var anyRecording: Bool { cameras.values.contains { $0.recording } }

    // MARK: - Berichten van camera's

    private func handle(_ message: PeerLink.Message, from: MCPeerID) {
        switch message.kind {
        case "status":
            cameras[from.displayName] = CameraState(recording: message.recording ?? false,
                                                    interrupted: message.interrupted ?? false,
                                                    info: message.info ?? "",
                                                    clips: message.clips ?? 0,
                                                    watch: message.watch ?? false)
        case "event":
            if let s = message.score { score = s }
            // Doorgeven aan de andere camera('s), zodat die ook de punten kennen en meeknippen.
            let others = peers.peers.filter { $0 != from }
            peers.send(message, to: others)
            if message.type == "var", let id = message.id, seenIDs.insert(id).inserted {
                waitingForVAR = true
            }
        default:
            break
        }
    }

    /// Clip binnen. Naam: "h|id|start" (⭐) of "v|id|start" (VAR).
    private func receive(_ url: URL, name: String, from: MCPeerID) {
        let parts = name.split(separator: "|").map(String.init)
        guard parts.count >= 2 else { return }
        let kind: Moment.Kind = parts[0] == "v" ? .replay : .highlight
        let id = parts[1]
        let date = parts.count > 2 ? Date(timeIntervalSince1970: Double(parts[2]) ?? Date().timeIntervalSince1970) : Date()

        let dest = store.appendingPathComponent("\(id)-\(from.displayName.filter { $0.isLetter || $0.isNumber }).mp4")
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.moveItem(at: url, to: dest)) != nil else { return }

        if let i = moments.firstIndex(where: { $0.id == id }) {
            moments[i].angles.removeAll { $0.name == from.displayName }
            moments[i].angles.append((name: from.displayName, url: dest))
            moments[i].angles.sort { $0.name < $1.name }
            if replay?.id == id { replay = moments[i] }
        } else {
            let moment = Moment(id: id, kind: kind, date: date, angles: [(name: from.displayName, url: dest)])
            moments.insert(moment, at: 0)
            if kind == .replay {
                waitingForVAR = false
                replay = moment
            }
        }
    }

    // MARK: - Opdrachten aan alle camera's

    private func command(_ type: String) {
        let id = UUID().uuidString
        if type == "var" { seenIDs.insert(id); waitingForVAR = true }
        peers.send(.init(kind: "cmd", type: type, time: Date().timeIntervalSince1970, id: id))
    }

    func startAll() { command("start") }
    func stopAll() { command("stop") }
    func highlightAll() { command("highlight") }
    func videoReviewAll() { command("var") }

    func delete(_ moment: Moment) {
        moment.angles.forEach { try? FileManager.default.removeItem(at: $0.url) }
        moments.removeAll { $0.id == moment.id }
    }

    func saveToPhotos(_ moment: Moment) async {
        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else { return }
        for angle in moment.angles {
            try? await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: angle.url)
            }
        }
    }
}

struct MasterView: View {
    @StateObject private var model = MasterModel()
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    scoreCard
                    camerasCard
                    controls
                    momentsList
                }
                .padding()
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Ventana Master")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel(Text("Settings"))
                }
            }
        }
        .sheet(isPresented: $showSettings) { DeviceSettingsView() }
        .fullScreenCover(item: $model.replay) { moment in
            ReplayView(title: moment.kind == .replay ? "VAR" : String(localized: "Rally"),
                       angles: moment.angles) { model.replay = nil }
                .id(moment.angles.count)     // opnieuw opbouwen als de tweede hoek binnenkomt
        }
        .overlay {
            if model.waitingForVAR {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text("VAR loading…").font(.headline)
                    Button("Cancel") { model.waitingForVAR = false }
                }
                .padding(32)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.shutdown()
        }
    }

    private var scoreCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Score").font(.caption).foregroundStyle(.secondary)
            Text(model.score).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var camerasCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Cameras").font(.headline)
                Spacer()
                PeerBadge(peers: model.peers)
            }
            if model.peers.peers.isEmpty {
                Text("Looking for cameras… Open Ventana on your iPhones, choose Camera and use the same court code.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(model.peers.peers, id: \.self) { peer in
                let state = model.cameras[peer.displayName] ?? CameraState()
                HStack(spacing: 10) {
                    Circle()
                        .fill(state.interrupted ? Color.orange : (state.recording ? Color.red : Color.gray))
                        .frame(width: 10, height: 10)
                    Text(peer.displayName).fontWeight(.semibold)
                    if state.watch { Image(systemName: "applewatch").foregroundStyle(.green) }
                    Text(state.interrupted ? String(localized: "Interrupted")
                         : (state.recording ? String(localized: "Buffer running") : String(localized: "Stopped")))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !state.info.isEmpty {
                        Text(state.info).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var controls: some View {
        let disabled = model.peers.peers.isEmpty
        return HStack(spacing: 12) {
            Button { model.anyRecording ? model.stopAll() : model.startAll() } label: {
                Label(model.anyRecording ? "Stop all" : "Start all",
                      systemImage: model.anyRecording ? "stop.fill" : "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.anyRecording ? .gray : .red)

            Button { model.highlightAll() } label: {
                Label("Save rally", systemImage: "star.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.ventanaGold)
            .foregroundStyle(.black)

            Button { model.videoReviewAll() } label: {
                Text("VAR").fontWeight(.heavy).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.ventanaViolet)
        }
        .controlSize(.large)
        .disabled(disabled)
    }

    private var momentsList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Moments").font(.headline)
            if model.moments.isEmpty {
                Text("Rallies and VAR replays from every camera appear here.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(model.moments) { moment in
                HStack(spacing: 12) {
                    ZStack(alignment: .topLeading) {
                        if let url = moment.angles.first?.url {
                            ClipThumbnail(url: url)
                        } else {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.gray.opacity(0.25))
                                .aspectRatio(16 / 9, contentMode: .fit)
                        }
                        Image(systemName: moment.kind == .replay ? "play.rectangle.fill" : "star.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(moment.kind == .replay ? Color.ventanaViolet : Color.ventanaGold)
                            .padding(5)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(4)
                    }
                    .frame(width: 140)
                    VStack(alignment: .leading) {
                        Text(moment.kind == .replay ? "VAR" : String(localized: "Rally"))
                            .fontWeight(.semibold)
                        Text("\(moment.date.formatted(date: .omitted, time: .shortened)) · \(moment.angles.count) camera(s)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.replay = moment } label: { Image(systemName: "play.fill") }
                        .accessibilityLabel(Text("Play"))
                    Menu {
                        Button("Save to Photos") { Task { await model.saveToPhotos(moment) } }
                        Button("Delete", role: .destructive) { model.delete(moment) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(Text("More"))
                }
                .padding(12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}
