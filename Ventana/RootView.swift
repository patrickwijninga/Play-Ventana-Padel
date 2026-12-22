import SwiftUI
import MultipeerConnectivity
import EventKit

/// Kiest bij de eerste start de rol van dit toestel:
/// camera (iPhone op het glas) of master (iPad die de camera's bedient en VAR toont).
struct RootView: View {
    @AppStorage("ventana.role") private var roleRaw = ""

    var body: some View {
        Group {
            #if DEBUG
            if let screen = TrainingDemo.screen { TrainingDemo(screen: screen) } else { main }
            #else
            main
            #endif
        }
        // Donker met goud, zoals playventana.nl.
        .preferredColorScheme(.dark)
        .tint(.ventanaGold)
    }

    @ViewBuilder private var main: some View {
        switch PeerLink.Role(rawValue: roleRaw) {
        case .camera?:
            PhoneView()
        case .master?:
            MasterView()
        case nil:
            RolePickerView(roleRaw: $roleRaw)
        }
    }
}

struct RolePickerView: View {
    @Binding var roleRaw: String
    @AppStorage("ventana.court") private var court = "1"
    @AppStorage("ventana.name") private var name = ""

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    roleButton(.camera, title: "Camera", detail: "Put this device on the glass. It films and saves your rallies.",
                               icon: "video.fill")
                    roleButton(.master, title: "Master", detail: "Controls one or two cameras and shows VAR replays from every angle. Best on an iPad.",
                               icon: "rectangle.split.2x1.fill")
                } header: {
                    Text("What does this device do?")
                }

                Section {
                    TextField(isPad ? "iPad" : "Camera 1", text: $name)
                    TextField("1", text: $court)
                        .keyboardType(.numberPad)
                } header: {
                    Text("Name and court code")
                } footer: {
                    Text("Give every device on the same court the same court code. Devices on other courts won't connect.")
                }
            }
            .navigationTitle("Ventana")
        }
    }

    private func roleButton(_ role: PeerLink.Role, title: LocalizedStringKey, detail: LocalizedStringKey, icon: String) -> some View {
        Button { roleRaw = role.rawValue } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2).frame(width: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// Instellingen vanuit het camera- of masterscherm: alleen rol wisselen; naam en baancode staan in de rolkeuze.
struct DeviceSettingsView: View {
    @AppStorage("ventana.role") private var roleRaw = ""
    @AppStorage("ventana.court") private var court = "1"
    @AppStorage("ventana.name") private var name = ""
    @AppStorage("ventana.names.us") private var usName = ""
    @AppStorage("ventana.names.them") private var themName = ""
    @AppStorage("ventana.long.auto") private var longAuto = true
    @AppStorage("ventana.long.seconds") private var longSeconds = 40
    @AppStorage("ventana.antiflicker") private var antiFlicker = false
    @AppStorage("ventana.calendar") private var useCalendar = false
    @AppStorage("ventana.fullmatch") private var fullMatch = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        LineupView()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Teams and players")
                            Text(verbatim: (usName.isEmpty ? "–" : usName) + "  vs  " + (themName.isEmpty ? "–" : themName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                } header: {
                    Text("Players")
                } footer: {
                    Text("Who plays left and right, and swapping partners after a match. Shown on the Watch and on the scoreboard.")
                }

                Section {
                    NavigationLink { FeaturesView() } label: {
                        Label("Functions on or off", systemImage: "switch.2")
                    }
                }

                Section {
                    Toggle("Film the whole match", isOn: $fullMatch)
                } header: {
                    Text("Whole match")
                } footer: {
                    Text("Keeps all footage from Start match until the next match, so you can save the whole match with the live score in view (Matches › the match). Uses about 10 GB per hour. Save it before you start a new match.")
                }

                LabeledContent("Role", value: roleRaw == PeerLink.Role.master.rawValue
                               ? String(localized: "Master") : String(localized: "Camera"))
                LabeledContent("Name", value: name.isEmpty ? "–" : name)
                LabeledContent("Court code", value: court)
                Button("Change role, name or court") {
                    dismiss()
                    roleRaw = ""
                }
                LabeledContent("Version", value: appVersion)

                Section {
                    Toggle("Save long rallies automatically", isOn: $longAuto)
                    if longAuto {
                        Stepper(value: $longSeconds, in: 20...90, step: 5) {
                            Text("Longer than \(longSeconds) s")
                        }
                    }
                } header: {
                    Text("Long rallies")
                } footer: {
                    Text("Measured from one point to the next, so the pause between points counts too.")
                }

                Section {
                    Toggle("Read padel bookings from Calendar", isOn: $useCalendar)
                        .onChange(of: useCalendar) { _, on in
                            guard on else { return }
                            Task {
                                let ok = (try? await EKEventStore().requestFullAccessToEvents()) ?? false
                                if !ok { useCalendar = false }
                            }
                        }
                } header: {
                    Text("Calendar")
                } footer: {
                    Text("Add the booking from your confirmation email to Calendar. Ventana then fills in the place, time and players of the match.")
                }

                Section {
                    Toggle("Prevent LED flicker", isOn: $antiFlicker)
                } header: {
                    Text("Lighting")
                } footer: {
                    Text("Turn on if the lights flicker in your videos. Fixes the shutter at 1/100 s, so the ball is a little less sharp.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// Klein icoontje: is er verbinding met de iPad of de camera's?
struct PeerBadge: View {
    @ObservedObject var peers: PeerLink

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: peers.role == .camera ? "ipad.landscape" : "video")
            if peers.role == .master { Text("\(peers.peers.count)") }
        }
        .foregroundStyle(peers.isConnected ? .green : .secondary)
        .accessibilityLabel(Text(peers.isConnected ? "Connected" : "Not connected"))
    }
}

/// Versienummer en build, bv. "0.2 (2)".
let appVersion: String = {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    return "\(version) (\(build))"
}()

// MARK: - Teams en spelers

/// Opstelling: per team een plek links en rechts, partners wisselen, en de spelerslijst.
struct LineupView: View {
    @ObservedObject private var store = PlayerStore.shared
    @State private var picking: SlotChoice?

    struct SlotChoice: Identifiable { let id: Int }

    var body: some View {
        Form {
            ForEach(0..<2, id: \.self) { team in
                Section {
                    slotRow(team * 2, side: Text("Left"))
                    slotRow(team * 2 + 1, side: Text("Right"))
                    Button {
                        store.swapSides(team)
                    } label: {
                        Label("Swap left and right", systemImage: "arrow.left.arrow.right")
                    }
                    .disabled(store.lineup[team * 2] == nil && store.lineup[team * 2 + 1] == nil)
                } header: {
                    team == 0 ? Text("Us") : Text("Them")
                } footer: {
                    if !store.teamName(team).isEmpty {
                        Text("Scoreboard: \(store.teamName(team))")
                    }
                }
            }

            Section {
                Button {
                    store.rotatePartners()
                } label: {
                    Label("Swap partners", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                }
                .disabled(!store.isFull)
                if let next = store.nextLineup() {
                    Text("Next: \(store.pairingText(next))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Next match")
            } footer: {
                Text("Goes through all three pairings, so everyone plays with everyone. Preferred sides are kept where possible.")
            }

            Section {
                NavigationLink {
                    PlayersListView()
                } label: {
                    LabeledContent("All players", value: "\(store.players.count)")
                }
            }
        }
        .navigationTitle("Teams")
        .sheet(item: $picking) { choice in
            PlayerPickerView(slot: choice.id)
        }
    }

    private func slotRow(_ slot: Int, side: Text) -> some View {
        Button {
            picking = SlotChoice(id: slot)
        } label: {
            HStack {
                side.foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                if let player = store.player(at: slot) {
                    Text(verbatim: player.name).foregroundStyle(.primary)
                    Spacer()
                    Text(verbatim: player.boardName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Choose player").foregroundStyle(Color.ventanaGold)
                    Spacer()
                }
            }
        }
    }
}

/// Speler kiezen voor één plek: nieuwe naam typen, of tikken op een suggestie.
/// Staat de gekozen speler al op een andere plek, dan ruilen ze.
struct PlayerPickerView: View {
    let slot: Int
    @ObservedObject private var store = PlayerStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    private static let slotNames: [LocalizedStringKey] = ["Us · left", "Us · right", "Them · left", "Them · right"]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("New player", text: $newName)
                            .textInputAutocapitalization(.words)
                            .submitLabel(.done)
                            .onSubmit(addNew)
                        Button("Add", action: addNew)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if !store.players.isEmpty {
                    Section {
                        ForEach(store.suggestions(for: slot)) { player in
                            Button {
                                store.assign(player.id, to: slot)
                                dismiss()
                            } label: {
                                row(player)
                            }
                        }
                    } header: {
                        Text("Suggestions")
                    }
                }
                if store.lineup[slot] != nil {
                    Section {
                        Button("Leave empty", role: .destructive) {
                            store.assign(nil, to: slot)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(Self.slotNames[slot])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func row(_ player: Player) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: player.name).foregroundStyle(.primary)
                if player.played > 0 {
                    Text("Played \(player.played)×").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let at = store.lineup.firstIndex(of: player.id) {
                Text(Self.slotNames[at])
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(at == slot ? Color.ventanaGold : .secondary)
            }
        }
    }

    private func addNew() {
        guard let player = store.add(name: newName) else { return }
        store.assign(player.id, to: slot)
        dismiss()
    }
}

/// Alle spelers: naam, naam op het scorebord, voorkeurskant en wie "ik" ben.
struct PlayersListView: View {
    @ObservedObject private var store = PlayerStore.shared

    var body: some View {
        List {
            ForEach(store.players.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { player in
                NavigationLink {
                    PlayerEditView(player: player)
                } label: {
                    HStack {
                        Text(verbatim: player.name)
                        if store.me == player.id {
                            Text("Me").font(.caption.weight(.bold)).foregroundStyle(Color.ventanaGold)
                        }
                        Spacer()
                        Text(verbatim: player.boardName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) { store.delete(player) } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("Players")
        .overlay {
            if store.players.isEmpty {
                ContentUnavailableView("No players yet", systemImage: "person.2",
                                       description: Text("Add players by tapping a spot under Teams."))
            }
        }
    }
}

struct PlayerEditView: View {
    @State var player: Player
    @ObservedObject private var store = PlayerStore.shared

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $player.name)
                    .textInputAutocapitalization(.words)
            }
            Section {
                TextField(player.boardName, text: $player.short)
                    .textInputAutocapitalization(.characters)
            } header: {
                Text("Name on the scoreboard")
            } footer: {
                Text("Short is best, like on TV. Leave empty to use the surname.")
            }
            Section {
                Picker("Preferred side", selection: $player.side) {
                    Text("No preference").tag(Int?.none)
                    Text("Left (revés)").tag(Int?.some(0))
                    Text("Right (drive)").tag(Int?.some(1))
                }
            } footer: {
                Text("Used when swapping partners.")
            }
            Section {
                Toggle("This is me", isOn: Binding(
                    get: { store.me == player.id },
                    set: { on in store.me = on ? player.id : (store.me == player.id ? nil : store.me) }))
            } footer: {
                Text("You stay in your own team when swapping partners.")
            }
        }
        .navigationTitle(Text(verbatim: player.name))
        .onDisappear { store.update(player) }
    }
}
