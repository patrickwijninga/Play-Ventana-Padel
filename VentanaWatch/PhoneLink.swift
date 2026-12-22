import Foundation
import Combine
import WatchConnectivity
import WatchKit

/// Stuurt punten en highlights naar de iPhone.
/// Elk bericht krijgt de tijd van de Watch mee ("t"), zodat de iPhone de rally op de juiste
/// seconde knipt, ook als het bericht later aankomt (bv. als je even buiten bereik bent).
/// Elk bericht krijgt ook een uniek "id", zodat de iPhone dubbel aangekomen berichten overslaat.
final class PhoneLink: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = PhoneLink()

    @Published var status = String(localized: "Connecting…")
    /// Spelersnamen per team, ingevuld op de iPhone (leeg = "Wij" / "Zij").
    @Published private(set) var names: [String] = UserDefaults.standard.stringArray(forKey: "ventana.names") ?? ["", ""]

    /// Instellingen voor training, ingesteld op de iPhone.
    @Published private(set) var config = TrainingConfig(UserDefaults.standard.dictionary(forKey: "ventana.training") ?? [:])
    /// Opdracht van de iPhone: training starten (true) of stoppen (false).
    @Published var remoteTraining: Bool?

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    /// `queueIfOffline: false` voor dingen die alleen nu zin hebben, zoals VAR.
    func send(_ payload: [String: Any], queueIfOffline: Bool = true) {
        var message = payload
        message["t"] = Date().timeIntervalSince1970
        message["id"] = UUID().uuidString
        let session = WCSession.default
        guard session.activationState == .activated else {
            setStatus(String(localized: "⚠️ Not connected yet"))
            return
        }
        if session.isReachable {
            session.sendMessage(message, replyHandler: { reply in
                self.setStatus(reply["status"] as? String ?? "✓")
            }, errorHandler: { _ in
                guard queueIfOffline else {
                    self.setStatus(String(localized: "iPhone out of range"))
                    return
                }
                // Niet gelukt (of alleen het antwoord kwam niet terug): in de wachtrij zetten.
                // Kwam het bericht toch aan, dan slaat de iPhone het dubbele exemplaar over dankzij "id".
                session.transferUserInfo(message)
                self.setStatus(String(localized: "📦 Queued"))
            })
        } else if queueIfOffline {
            session.transferUserInfo(message)
            setStatus(String(localized: "📦 Queued (iPhone out of range)"))
        } else {
            setStatus(String(localized: "iPhone out of range"))
        }
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { self.status = text }
    }

    /// Uitslag van een ⭐ die de iPhone later nastuurt (clip klaar of mislukt).
    private func handleResult(_ msg: [String: Any]) {
        if let command = msg["trainingCommand"] as? String {
            DispatchQueue.main.async { self.remoteTraining = command == "start" }
            return
        }
        guard let text = msg["result"] as? String else { return }
        let ok = (msg["ok"] as? Bool) ?? false
        DispatchQueue.main.async {
            self.status = text
            WKInterfaceDevice.current().play(ok ? .success : .failure)
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleResult(message)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        handleResult(userInfo)
    }

    /// De iPhone stuurt de namen als "applicationContext": altijd de laatste stand, ook als de Watch-app dicht was.
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        applyNames(applicationContext)
    }

    private func applyNames(_ context: [String: Any]) {
        if let settings = context["training"] as? [String: Any] {
            UserDefaults.standard.set(settings, forKey: "ventana.training")
            DispatchQueue.main.async { self.config = TrainingConfig(settings) }
        }
        guard let list = context["names"] as? [String], list.count == 2 else { return }
        UserDefaults.standard.set(list, forKey: "ventana.names")
        DispatchQueue.main.async { self.names = list }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        applyNames(session.receivedApplicationContext)
        setStatus(session.isReachable ? "iPhone ✓" : String(localized: "Open Ventana on your iPhone"))
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        setStatus(session.isReachable ? "iPhone ✓" : String(localized: "iPhone out of range"))
    }
}
