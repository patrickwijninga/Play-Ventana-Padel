import Foundation
import Combine
import MultipeerConnectivity
import UIKit

/// Verbindt de toestellen op één baan: één iPad (master) en een of twee iPhones (camera's).
/// Werkt via wifi/bluetooth in de buurt, zonder internet. Camera's maken zich bekend;
/// de master nodigt ze uit. Alleen toestellen met dezelfde baancode vinden elkaar,
/// zodat je op een club met meerdere banen niet bij de buren binnenkomt.
final class PeerLink: NSObject, ObservableObject,
                      MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {

    enum Role: String { case camera, master }

    /// Eén bericht tussen toestellen. Alle velden optioneel, zodat oude en nieuwe versies elkaar blijven begrijpen.
    struct Message: Codable {
        var kind: String                 // "event" (van de Watch), "cmd" (van de master), "status" (van een camera)
        var type: String? = nil          // point, undo, reset, highlight, var / start, stop
        var time: Double? = nil
        var id: String? = nil
        var score: String? = nil
        var recording: Bool? = nil
        var interrupted: Bool? = nil
        var info: String? = nil
        var clips: Int? = nil
        var watch: Bool? = nil
        var team: Int? = nil             // bij een punt: wie het won
        var server: Int? = nil           // wie dat punt serveerde
        var pre: PointOutlook? = nil     // wat het punt vooraf betekende
        var board: Board? = nil          // de stand na deze gebeurtenis
    }

    static let serviceType = "ventana"

    let role: Role
    let me: MCPeerID
    let courtCode: String
    private let session: MCSession
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private let inbox: URL

    /// Verbonden toestellen (alleen op de main thread).
    @Published private(set) var peers: [MCPeerID] = []

    var onMessage: (@MainActor (Message, MCPeerID) -> Void)?
    var onFile: (@MainActor (URL, String, MCPeerID) -> Void)?

    init(role: Role) {
        self.role = role
        let defaults = UserDefaults.standard
        courtCode = defaults.string(forKey: "ventana.court").flatMap { $0.isEmpty ? nil : $0 } ?? "1"
        let name = defaults.string(forKey: "ventana.name").flatMap { $0.isEmpty ? nil : $0 }
            ?? (role == .master ? "iPad" : "Camera")
        me = MCPeerID(displayName: String(name.prefix(40)))
        session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        inbox = FileManager.default.temporaryDirectory.appendingPathComponent("inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        super.init()
        session.delegate = self
        start()
    }

    deinit { stop() }

    private func start() {
        switch role {
        case .camera:
            let adv = MCNearbyServiceAdvertiser(peer: me,
                                                discoveryInfo: ["role": Role.camera.rawValue, "court": courtCode],
                                                serviceType: Self.serviceType)
            adv.delegate = self
            adv.startAdvertisingPeer()
            advertiser = adv
        case .master:
            let br = MCNearbyServiceBrowser(peer: me, serviceType: Self.serviceType)
            br.delegate = self
            br.startBrowsingForPeers()
            browser = br
        }
    }

    func stop() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session.disconnect()
    }

    var isConnected: Bool { !peers.isEmpty }

    // MARK: - Versturen

    func send(_ message: Message, to targets: [MCPeerID]? = nil) {
        let list = (targets ?? session.connectedPeers).filter { session.connectedPeers.contains($0) }
        guard !list.isEmpty, let data = try? JSONEncoder().encode(message) else { return }
        try? session.send(data, toPeers: list, with: .reliable)
    }

    /// Stuurt een clip naar alle verbonden toestellen (in de praktijk: de master).
    func sendFile(_ url: URL, name: String) {
        for peer in session.connectedPeers {
            session.sendResource(at: url, withName: name, toPeer: peer, withCompletionHandler: nil)
        }
    }

    // MARK: - MCSessionDelegate

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let list = session.connectedPeers
        DispatchQueue.main.async { self.peers = list }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let message = try? JSONDecoder().decode(Message.self, from: data) else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onMessage?(message, peerID) } }
    }

    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String,
                 fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {
        // Het tijdelijke bestand verdwijnt na deze functie: eerst verplaatsen.
        guard error == nil, let localURL else { return }
        let dest = inbox.appendingPathComponent(UUID().uuidString + ".mp4")
        do {
            try FileManager.default.moveItem(at: localURL, to: dest)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.onFile?(dest, resourceName, peerID) } }
        } catch {}
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}

    // MARK: - Camera: uitnodiging van de master aannemen (alleen met dezelfde baancode)

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let code = context.flatMap { String(data: $0, encoding: .utf8) }
        invitationHandler(code == courtCode, code == courtCode ? session : nil)
    }

    // MARK: - Master: camera's met dezelfde baancode uitnodigen

    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard info?["role"] == Role.camera.rawValue, info?["court"] == courtCode else { return }
        browser.invitePeer(peerID, to: session, withContext: courtCode.data(using: .utf8), timeout: 20)
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
}
