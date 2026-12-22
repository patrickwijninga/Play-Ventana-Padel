import SwiftUI
import WatchKit

struct WatchView: View {
    @StateObject private var engine = ScoreEngine()
    @StateObject private var link = PhoneLink.shared
    @StateObject private var workout = WorkoutManager()
    @StateObject private var training = TrainingManager()
    @State private var askStart = false
    #if DEBUG
    @State private var page = Int(ProcessInfo.processInfo.environment["VENTANA_PAGE"] ?? "") ?? 1
    #else
    @State private var page = 1
    #endif

    /// Ongeveer de rondingen van het Watch-scherm, zodat de onderste knoppen tot in de hoeken lopen.
    private let screenCorner: CGFloat = 30
    private let inner: CGFloat = 10

    /// Versienummer en build, bv. "0.2 (2)".
    private static let version: String = {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }()

    var body: some View {
        TabView(selection: $page) {
            // Veeg naar rechts voor de training.
            if link.config.enabled {
                TrainingWatchView(training: training, workout: workout, link: link).tag(0)
            }
            scorePage.tag(1)
            settingsPage.tag(2)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))   // geen puntjes onderin: meer ruimte
        .onAppear { training.config = link.config }
        .onChange(of: link.config) { _, new in training.config = new }
        .onChange(of: link.remoteTraining) { _, command in
            guard let command else { return }
            link.remoteTraining = nil
            if command {
                training.begin(workout: workout, tell: false)
                page = 0
            } else {
                training.finish(workout: workout, tell: false)
            }
        }
        .confirmationDialog("Who serves first?", isPresented: $askStart, titleVisibility: .visible) {
            Button(teamName(0)) { startMatch(server: 0) }
            Button(teamName(1)) { startMatch(server: 1) }
            Button("Don't track serve") { startMatch(server: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if engine.canUndo { Text("The current score will be cleared.") }
        }
    }

    // MARK: - Scorepagina

    private var scorePage: some View {
        NavigationStack {
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    teamTile(0, color: .blue)
                    teamTile(1, color: .orange)
                }
                actionRow.frame(height: 54)
            }
            .ignoresSafeArea(edges: [.horizontal, .bottom])
            .toolbar {
                // Setstand naast de klok, zodat de knoppen de rest van het scherm krijgen.
                ToolbarItem(placement: .topBarLeading) { topLine }
            }
        }
    }

    @ViewBuilder private var topLine: some View {
        if engine.state.isStarPoint {
            Text("★ STAR POINT")
                .font(.system(size: 14, weight: .heavy))
                .foregroundStyle(Color.ventanaGold)
        } else {
            Text(setsLine)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    /// Eén team: naam, punten zo groot als past, en het aantal games eronder.
    /// Het groene bolletje staat bij het team dat serveert.
    private func teamTile(_ t: Int, color: Color) -> some View {
        let serving = engine.state.currentServer == t && engine.state.winner == nil
        let shape = UnevenRoundedRectangle(topLeadingRadius: inner, bottomLeadingRadius: inner,
                                           bottomTrailingRadius: inner, topTrailingRadius: inner,
                                           style: .continuous)
        return Button { score(t) } label: {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                        .opacity(serving ? 1 : 0)
                        .accessibilityHidden(true)
                    Text(tileName(t))
                        .font(.system(size: 12, weight: .semibold).width(.condensed))
                        .lineLimit(1)
                        .minimumScaleFactor(0.45)
                }
                .padding(.horizontal, 6)
                .padding(.top, 4)

                Text(engine.state.pointLabel(t))
                    .font(.system(size: 120, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.2)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text(verbatim: "\(engine.state.games[t])")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.bottom, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(color.opacity(0.4), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tileName(t)))
        .accessibilityValue(Text(verbatim: "\(engine.state.pointLabel(t)), games \(engine.state.games[t])"))
        .accessibilityHint(serving ? Text("Serving") : Text(verbatim: ""))
    }

    private var actionRow: some View {
        HStack(spacing: 3) {
            actionButton(Color.gray.opacity(0.35), bottomLeading: screenCorner, width: 44,
                         disabled: !engine.canUndo, action: undo) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 18, weight: .bold))
            }
            .accessibilityLabel(Text("Undo"))
            actionButton(.ventanaGold, bottomTrailing: link.config.showVAR ? nil : screenCorner, action: highlight) {
                Image(systemName: "star.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.black)
            }
            .accessibilityLabel(Text("Save rally"))
            if link.config.showVAR {
                actionButton(.ventanaViolet, bottomTrailing: screenCorner, action: videoReview) {
                    Text("VAR")
                        .font(.system(size: 18, weight: .heavy))
                        .foregroundStyle(.white)
                }
            }
        }
    }

    /// Knop die de hele beschikbare ruimte vult. Buitenste hoeken volgen het scherm.
    private func actionButton<L: View>(_ color: Color, bottomLeading: CGFloat? = nil, bottomTrailing: CGFloat? = nil,
                                       width: CGFloat? = nil, disabled: Bool = false,
                                       action: @escaping () -> Void,
                                       @ViewBuilder label: () -> L) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: inner, bottomLeadingRadius: bottomLeading ?? inner,
                                           bottomTrailingRadius: bottomTrailing ?? inner, topTrailingRadius: inner,
                                           style: .continuous)
        return Button(action: action) {
            label()
                .frame(maxWidth: width ?? .infinity, maxHeight: .infinity)
                .background(color, in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .frame(width: width)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }

    private var setsLine: String {
        let s = engine.state
        let done = s.sets.map { "\($0[0])-\($0[1])" }.joined(separator: " ")
        if let w = s.winner {
            return "🏆 " + teamName(w) + " · " + done
        }
        let games = "\(s.games[0])-\(s.games[1])" + (s.tiebreak ? " TB" : "")
        return done.isEmpty ? games : done + " · " + games
    }

    // MARK: - Namen

    /// Naam van het team zoals ingevuld op de iPhone, anders "Wij" / "Zij".
    private func teamName(_ t: Int) -> String {
        let name = link.names[t].trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
        return t == 0 ? String(localized: "Us") : String(localized: "Them")
    }

    private func tileName(_ t: Int) -> String {
        let name = link.names[t].trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
        return t == 0 ? String(localized: "US") : String(localized: "THEM")
    }

    // MARK: - Instellingen (veeg naar links)

    private var settingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                // Eén knop om te beginnen: score op 0-0, training aan en de iPhone gaat filmen.
                Button("Start match") { askStart = true }
                    .tint(.green)

                if engine.state.server != nil && engine.state.winner == nil {
                    Button("Switch server") {
                        engine.switchServer()
                        WKInterfaceDevice.current().play(.click)
                        link.send(["type": "serve", "score": engine.state.summary, "board": engine.state.board])
                    }
                }

                if workout.running && !training.active {
                    Button("Stop workout") { workout.stop() }
                        .tint(.red)
                }

                Divider().padding(.vertical, 4)

                Text("At 40-40")
                    .font(.system(size: 16, weight: .bold))
                modeRow(.starPoint, "★ Star Point", "Twice advantage, then one deciding point")
                modeRow(.goldenPoint, "Golden point", "One deciding point straight away")
                modeRow(.advantage, "Advantage", "Classic advantage, no limit")

                Divider().padding(.vertical, 4)

                Text(link.status)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(verbatim: "Ventana \(Self.version)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func modeRow(_ mode: DeuceMode, _ title: LocalizedStringKey, _ info: LocalizedStringKey) -> some View {
        let on = engine.deuceMode == mode
        return Button {
            engine.deuceMode = mode
            WKInterfaceDevice.current().play(.click)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(on ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                    Text(info)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Color.green.opacity(0.22) : Color.gray.opacity(0.22),
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Acties

    /// Nieuwe wedstrijd: score op 0-0, training starten (als die nog niet loopt)
    /// en de iPhone laten filmen. Dat laatste doet de iPhone bij het bericht "reset".
    private func startMatch(server: Int?) {
        engine.reset(server: server)
        if !workout.running { workout.start() }
        WKInterfaceDevice.current().play(.start)
        link.send(["type": "reset", "score": engine.state.summary, "board": engine.state.board])
    }

    private func score(_ t: Int) {
        guard engine.state.winner == nil else { return }
        if !workout.running { workout.start() }   // eerste punt start automatisch de training
        let before = engine.state
        let look = before.outlook(mode: engine.deuceMode)
        engine.point(t)
        WKInterfaceDevice.current().play(.click)
        var message: [String: Any] = [
            "type": "point", "team": t,
            "score": engine.state.summary, "board": engine.state.board,
            // Wat dit punt vooraf betekende, voor de statistieken op de iPhone.
            "pre": ["game": look.game, "set": look.set, "match": look.match],
        ]
        if let s = before.currentServer { message["server"] = s }
        link.send(message)
    }

    private func undo() {
        engine.undo()
        link.send(["type": "undo", "score": engine.state.summary, "board": engine.state.board])
    }

    /// VAR: laat de laatste seconden meteen terugzien op de iPhone of iPad, vertraagd.
    private func videoReview() {
        WKInterfaceDevice.current().play(.start)
        link.send(["type": "var"], queueIfOffline: false)
    }

    private func highlight() {
        WKInterfaceDevice.current().play(.start)
        link.send(["type": "highlight"])
    }
}

// Huisstijl, zoals playventana.nl en de iPhone-app.
extension Color {
    static let ventanaGold = Color(red: 0xF5 / 255, green: 0xC5 / 255, blue: 0x42 / 255)
    static let ventanaViolet = Color(red: 0xA7 / 255, green: 0x8B / 255, blue: 0xFA / 255)
}
