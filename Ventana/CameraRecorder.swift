import AVFoundation
import Combine
import CoreImage
import UIKit

/// Filmt doorlopend in stukjes van een paar seconden en bewaart alleen de laatste minuten.
/// Bij een highlight worden de stukjes rond de rally aan elkaar geplakt tot één clip.
final class CameraRecorder: NSObject, ObservableObject,
                            AVCaptureVideoDataOutputSampleBufferDelegate,
                            AVCaptureAudioDataOutputSampleBufferDelegate,
                            @unchecked Sendable {

    struct Segment {
        let url: URL
        let start: Date
        let duration: Double
        var end: Date { start.addingTimeInterval(duration) }
    }

    /// Een stukje waarvan het beeld al klaar is, maar dat nog even open blijft voor geluid
    /// dat later binnenkomt dan het beeld (geluid loopt altijd iets achter).
    private struct Closing {
        let writer: AVAssetWriter
        let audioInput: AVAssetWriterInput?
        let startPTS: CMTime
        let endPTS: CMTime
        let start: Date
    }

    enum ClipError: LocalizedError {
        case noFootage, failed
        var errorDescription: String? {
            switch self {
            case .noFootage: return String(localized: "No footage of that moment in the buffer")
            case .failed: return String(localized: "Couldn't make the clip")
            }
        }
    }

    let session = AVCaptureSession()
    let segmentLength: Double = 4        // seconden per stukje
    let keepSeconds: Double = 180        // zoveel seconden blijft in de buffer

    @Published private(set) var isRecording = false
    @Published private(set) var interrupted = false
    @Published private(set) var message = ""
    @Published private(set) var lensLabel = ""

    static let clipsDir: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let segmentDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("segments", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)          // oude buffer opruimen bij opstarten
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let queue = DispatchQueue(label: "ventana.recorder")
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var device: AVCaptureDevice?
    private var configured = false
    private var observers: [NSObjectProtocol] = []
    private var pressureObservation: NSKeyValueObservation?

    // Alleen aanraken op `queue`
    private var recording = false
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var closing: Closing?
    private var segStartPTS = CMTime.invalid
    private var segStartWall = Date()
    private var lastVideoPTS = CMTime.invalid
    private var segments: [Segment] = []
    private var captureTransform = CGAffineTransform.identity
    /// Hele wedstrijd filmen: alles vanaf dit moment bewaren (nil = alleen de buffer van een paar minuten).
    private var keepFrom: Date?

    // Alleen op de main thread
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    /// Ongeveer één beeldje; gebruikt om het laatste frame van een stukje niet af te kappen.
    private let frameTime = CMTime(value: 1, timescale: 30)

    // MARK: - Opstarten

    func setup() async {
        guard !configured else { return }
        configured = true
        let videoOK = await AVCaptureDevice.requestAccess(for: .video)
        let audioOK = await AVCaptureDevice.requestAccess(for: .audio)
        guard videoOK else {
            post(String(localized: "No camera access. Turn it on in Settings › Ventana."))
            return
        }
        observeSession()
        queue.async {
            self.configureSession(withAudio: audioOK)
            self.session.startRunning()
            DispatchQueue.main.async {
                self.setupRotation()
                self.observePressure()
            }
        }
    }

    private func configureSession(withAudio: Bool) {
        session.beginConfiguration()
        session.sessionPreset = .high
        // Groothoek (0,5×) als die er is: past beter een hele baan in beeld.
        let cam = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        guard let cam, let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) else {
            session.commitConfiguration()
            post(String(localized: "Camera not available"))
            return
        }
        session.addInput(input)
        device = cam
        configureSportsFormat(cam)
        let label = cam.deviceType == .builtInUltraWideCamera ? "0,5×" : "1×"
        DispatchQueue.main.async { self.lensLabel = label }

        if withAudio,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
        }

        videoOut.alwaysDiscardsLateVideoFrames = false
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        session.commitConfiguration()
    }

    /// Beeldsnelheid als het toestel niet warm is.
    private var targetFPS: Double = 30
    /// Staat de camera in het 60 fps-formaat? Dan kan hij wisselen tussen 30 en 60.
    private var sportsFormat = false

    /// Sportinstelling: 1080p op 60 fps en een korte sluitertijd (max 1/250 s),
    /// zodat bal en rackets scherp blijven. In weinig licht wordt het beeld wat korreliger,
    /// maar niet meer vegerig. Lukt het niet, dan blijft de standaardinstelling staan.
    private func configureSportsFormat(_ cam: AVCaptureDevice) {
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        }
        let kandidaten = cam.formats.filter { f in
            let d = dims(f)
            return d.width == 1920 && d.height == 1080
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 60 }
        }
        let gewoon = kandidaten.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        guard let format = gewoon.first ?? kandidaten.first else { return }
        do {
            try cam.lockForConfiguration()
            cam.activeFormat = format
            let frame = CMTime(value: 1, timescale: 60)
            cam.activeVideoMinFrameDuration = frame
            cam.activeVideoMaxFrameDuration = frame
            targetFPS = 60
            sportsFormat = true
            applyShutterLimit(cam)
            cam.unlockForConfiguration()
        } catch {}
    }

    /// Ledverlichting die knippert: sluitertijd vast op 1/100 s. Het lichtnet is hier 50 Hz,
    /// dus de lampen knipperen 100 keer per seconde. Met precies 1/100 s valt in elk beeldje
    /// één hele knipper, zodat het beeld niet meer flikkert. Nadeel: de bal is iets minder scherp.
    private var antiFlicker: Bool { UserDefaults.standard.bool(forKey: "ventana.antiflicker") }
    private var flickerTimer: DispatchSourceTimer?

    /// Gewoon: maximaal 1/250 s belichting. Met anti-flikker: vast 1/100 s en de ISO regelt de helderheid.
    /// Moet binnen lockForConfiguration worden aangeroepen.
    private func applyShutterLimit(_ cam: AVCaptureDevice) {
        let f = cam.activeFormat
        if antiFlicker, cam.isExposureModeSupported(.custom) {
            let honderdste = CMTime(value: 1, timescale: 100)
            let duur = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(honderdste, f.maxExposureDuration))
            let iso = min(max(cam.iso, f.minISO), f.maxISO)
            cam.setExposureModeCustom(duration: duur, iso: iso, completionHandler: nil)
            startFlickerLoop()
            return
        }
        stopFlickerLoop()
        let kort = CMTime(value: 1, timescale: 250)
        let grens = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(kort, f.maxExposureDuration))
        if cam.isExposureModeSupported(.continuousAutoExposure) {
            cam.exposureMode = .continuousAutoExposure
        }
        cam.activeMaxExposureDuration = grens
    }

    /// Instelling gewijzigd: belichting opnieuw instellen.
    func refreshExposure() {
        queue.async { [weak self] in
            guard let self, let cam = self.device else { return }
            do {
                try cam.lockForConfiguration()
                self.applyShutterLimit(cam)
                cam.unlockForConfiguration()
            } catch {}
        }
    }

    private func startFlickerLoop() {
        guard flickerTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.4)
        timer.setEventHandler { [weak self] in self?.adjustISO() }
        timer.resume()
        flickerTimer = timer
    }

    private func stopFlickerLoop() {
        flickerTimer?.cancel()
        flickerTimer = nil
    }

    /// Bij vaste sluitertijd zelf de ISO bijsturen, zodat het beeld niet te donker of te licht wordt.
    private func adjustISO() {
        guard let cam = device, cam.exposureMode == .custom, !cam.isAdjustingExposure else { return }
        let offset = cam.exposureTargetOffset          // in EV; negatief = te donker
        guard offset.isFinite, abs(offset) > 0.15 else { return }
        let f = cam.activeFormat
        let iso = min(max(cam.iso * powf(2, -offset * 0.7), f.minISO), f.maxISO)
        guard abs(iso - cam.iso) > 1 else { return }
        do {
            try cam.lockForConfiguration()
            cam.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: iso, completionHandler: nil)
            cam.unlockForConfiguration()
        } catch {}
    }

    func attach(previewLayer layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        setupRotation()
    }

    private func setupRotation() {
        guard let device, let layer = previewLayer, rotation == nil else { return }
        let rc = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotation = rc
        Self.apply(rc.videoRotationAngleForHorizonLevelPreview, to: layer)
        rotationObservation = rc.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak layer] rc, _ in
            let angle = rc.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                if let layer { Self.apply(angle, to: layer) }
            }
        }
    }

    private static func apply(_ angle: CGFloat, to layer: AVCaptureVideoPreviewLayer) {
        guard let conn = layer.connection, conn.isVideoRotationAngleSupported(angle) else { return }
        conn.videoRotationAngle = angle
    }

    // MARK: - Onderbrekingen en warmte

    /// Telefoontje, camera elders in gebruik, oververhitting: dan stopt de camera zonder dat
    /// `recording` verandert. We laten dat zien, zodat er niet "Buffer loopt" staat terwijl er niets gebeurt.
    private func observeSession() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                        object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            var reason = String(localized: "camera temporarily unavailable")
            if let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
               let r = AVCaptureSession.InterruptionReason(rawValue: raw) {
                switch r {
                case .videoDeviceNotAvailableInBackground: reason = String(localized: "app not in the foreground")
                case .audioDeviceInUseByAnotherClient: reason = String(localized: "microphone in use (phone call?)")
                case .videoDeviceInUseByAnotherClient: reason = String(localized: "camera in use by another app")
                case .videoDeviceNotAvailableWithMultipleForegroundApps: reason = String(localized: "another app on screen")
                case .videoDeviceNotAvailableDueToSystemPressure: reason = String(localized: "phone too hot")
                default: break
                }
            }
            self.interrupted = true
            self.message = String(localized: "⚠️ Recording interrupted: \(reason)")
            // Het lopende stukje meteen afsluiten, zodat de beelden van vlak vóór de onderbreking
            // al bruikbaar zijn voor een ⭐.
            self.queue.async {
                if self.writer != nil, self.lastVideoPTS.isValid {
                    self.rollover(endAt: CMTimeAdd(self.lastVideoPTS, self.frameTime))
                }
                self.finishClosing()
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                        object: session, queue: .main) { [weak self] _ in
            self?.interrupted = false
            self?.message = ""
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                        object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            let detail = error?.localizedDescription ?? String(localized: "unknown")
            self.message = String(localized: "⚠️ Camera error: \(detail)")
            // Na een reset van de mediadiensten kan de sessie gewoon opnieuw starten.
            if error?.code == .mediaServicesWereReset {
                self.queue.async {
                    if !self.session.isRunning { self.session.startRunning() }
                }
            }
        })
    }

    /// Bij een warme telefoon minder beeldjes per seconde, zodat iOS de camera niet uitzet.
    private func observePressure() {
        guard let device, pressureObservation == nil else { return }
        pressureObservation = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] dev, _ in
            let level = dev.systemPressureState.level
            self?.queue.async { self?.adjustFrameRate(for: level) }
        }
    }

    private func adjustFrameRate(for level: AVCaptureDevice.SystemPressureState.Level) {
        guard let device else { return }
        let fps: Double?
        let text: String
        switch level {
        case .serious:  fps = 20; text = String(localized: "🌡️ Phone getting warm: 20 fps")
        case .critical: fps = 15; text = String(localized: "🌡️ Phone is hot: 15 fps. Move it out of the sun!")
        case .shutdown: fps = nil; text = String(localized: "🔥 Phone too hot: camera stopping")
        default:        fps = nil; text = ""
        }
        do {
            try device.lockForConfiguration()
            if let fps, device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps }) {
                let d = CMTime(value: 1, timescale: CMTimeScale(fps))
                device.activeVideoMinFrameDuration = d
                device.activeVideoMaxFrameDuration = d
            } else {
                // terug naar de normale snelheid (60 fps als het formaat dat kan)
                let d = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
                device.activeVideoMinFrameDuration = d
                device.activeVideoMaxFrameDuration = d
            }
            applyShutterLimit(device)
            device.unlockForConfiguration()
        } catch {}
        // Alleen een melding tonen/weghalen als het om warmte gaat; andere meldingen laten staan.
        DispatchQueue.main.async {
            if !text.isEmpty { self.message = text }
            else if self.message.hasPrefix("🌡️") || self.message.hasPrefix("🔥") { self.message = "" }
        }
    }

    // MARK: - Opname aan/uit

    func start() {
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let transform = CGAffineTransform(rotationAngle: angle * .pi / 180)
        queue.async {
            self.captureTransform = transform
            self.lastVideoPTS = .invalid
            self.recording = true
        }
        isRecording = true
        message = ""
    }

    func stop() {
        queue.async {
            self.recording = false
            if self.lastVideoPTS.isValid {
                self.rollover(endAt: CMTimeAdd(self.lastVideoPTS, self.frameTime))
            }
            self.finishClosing()
            self.lastVideoPTS = .invalid
        }
        isRecording = false
    }

    /// Alles stoppen (bij wisselen van rol): opname en camera.
    func shutdown() {
        stop()
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /// Zit dit moment (nog) in de buffer? Voor een ⭐ die pas na Stop binnenkomt.
    func hasFootage(at time: Date) -> Bool {
        queue.sync { segments.contains { $0.start <= time && $0.end > time.addingTimeInterval(-15) } }
    }

    // MARK: - Frames binnenkrijgen

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard recording else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if let w = writer, w.status == .failed {
            let detail = w.error?.localizedDescription ?? String(localized: "unknown")
            post(String(localized: "Recording error: \(detail)"))
            try? FileManager.default.removeItem(at: w.outputURL)
            writer = nil
            videoInput = nil
            audioInput = nil
        }

        if output === videoOut {
            // Gat in de beelden (onderbreking)? Dan het stukje afsluiten bij het laatste echte beeld,
            // anders "bevriest" dat beeld over het hele gat en kloppen de tijden in de clip niet meer.
            if writer != nil, lastVideoPTS.isValid, CMTimeGetSeconds(CMTimeSubtract(pts, lastVideoPTS)) > 1 {
                rollover(endAt: CMTimeAdd(lastVideoPTS, frameTime))
                finishClosing()
            }
            if writer == nil {
                startSegment(at: pts)
            } else if CMTimeGetSeconds(CMTimeSubtract(pts, segStartPTS)) >= segmentLength {
                rollover(endAt: pts)
                startSegment(at: pts)
            }
            if let vi = videoInput, vi.isReadyForMoreMediaData {
                vi.append(sampleBuffer)
            }
            lastVideoPTS = pts
            // Vangnet: kwam er geen geluid meer, sluit het vorige stukje dan toch af.
            if let c = closing, CMTimeGetSeconds(CMTimeSubtract(pts, c.endPTS)) > 1 {
                finishClosing()
            }
        } else {
            appendAudio(sampleBuffer, pts: pts)
        }
    }

    /// Geluid komt iets later binnen dan beeld. Geluid van vóór de knip gaat dus nog naar het
    /// vorige stukje; een geluidsbuffer die precies over de knip valt, wordt in tweeën gesplitst.
    /// Zo zit er bij het aan elkaar plakken geen gaatje (tikje) in het geluid.
    private func appendAudio(_ sb: CMSampleBuffer, pts: CMTime) {
        if let c = closing {
            if CMTimeCompare(pts, c.endPTS) < 0 {
                let (head, tail) = split(sb, at: c.endPTS)
                if let head, let ai = c.audioInput, ai.isReadyForMoreMediaData { ai.append(head) }
                if let tail {
                    finishClosing()                  // alles van vóór de knip is nu binnen
                    appendToCurrent(tail)
                }
                return
            }
            finishClosing()
        }
        appendToCurrent(sb)
    }

    private func appendToCurrent(_ sb: CMSampleBuffer) {
        guard writer != nil, let ai = audioInput else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        var buffer: CMSampleBuffer? = sb
        if CMTimeCompare(pts, segStartPTS) < 0 {
            buffer = split(sb, at: segStartPTS).1       // alleen het deel ná het begin van dit stukje
        }
        if let buffer, ai.isReadyForMoreMediaData { ai.append(buffer) }
    }

    /// Splitst een (PCM-)geluidsbuffer op tijdstip `t`. Geeft (vóór t, vanaf t).
    /// Lukt splitsen niet, dan gaat de hele buffer naar de kant waar het grootste deel valt.
    private func split(_ sb: CMSampleBuffer, at t: CMTime) -> (CMSampleBuffer?, CMSampleBuffer?) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let count = CMSampleBufferGetNumSamples(sb)
        guard count > 0 else { return (nil, nil) }
        let dur = CMSampleBufferGetDuration(sb)
        let end = dur.isValid ? CMTimeAdd(pts, dur) : pts
        if CMTimeCompare(end, t) <= 0 { return (sb, nil) }
        if CMTimeCompare(pts, t) >= 0 { return (nil, sb) }

        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mSampleRate > 0 else {
            let headSeconds = CMTimeGetSeconds(CMTimeSubtract(t, pts))
            return headSeconds * 2 > CMTimeGetSeconds(dur) ? (sb, nil) : (nil, sb)
        }
        let k = Int((CMTimeGetSeconds(CMTimeSubtract(t, pts)) * asbd.mSampleRate).rounded())
        guard k > 0 else { return (nil, sb) }
        guard k < count else { return (sb, nil) }

        var head: CMSampleBuffer?
        var tail: CMSampleBuffer?
        let s1 = CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb,
                                                        sampleRange: CFRange(location: 0, length: k),
                                                        sampleBufferOut: &head)
        let s2 = CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb,
                                                        sampleRange: CFRange(location: k, length: count - k),
                                                        sampleBufferOut: &tail)
        if s1 == noErr, s2 == noErr { return (head, tail) }
        return k * 2 > count ? (sb, nil) : (nil, sb)
    }

    private func startSegment(at pts: CMTime) {
        let url = segmentDir.appendingPathComponent(UUID().uuidString + ".mp4")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }

        let vi = AVAssetWriterInput(mediaType: .video,
                                    outputSettings: videoOut.recommendedVideoSettingsForAssetWriter(writingTo: .mp4))
        vi.expectsMediaDataInRealTime = true
        vi.transform = captureTransform
        if w.canAdd(vi) { w.add(vi) }

        var ai: AVAssetWriterInput?
        if let settings = audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mp4) {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            if w.canAdd(input) {
                w.add(input)
                ai = input
            }
        }

        guard w.startWriting() else {
            post(String(localized: "Couldn't start recording"))
            return
        }
        w.startSession(atSourceTime: pts)
        writer = w
        videoInput = vi
        audioInput = ai
        segStartPTS = pts
        // Frametijd omrekenen naar kloktijd, zodat we met de tijden van de Watch kunnen knippen.
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
        segStartWall = Date().addingTimeInterval(-CMTimeGetSeconds(CMTimeSubtract(hostNow, pts)))
    }

    /// Beeld van het huidige stukje afsluiten. Het stukje blijft nog even open voor nakomend geluid.
    private func rollover(endAt endPTS: CMTime) {
        guard let w = writer else { return }
        finishClosing()
        videoInput?.markAsFinished()
        let c = Closing(writer: w, audioInput: audioInput, startPTS: segStartPTS, endPTS: endPTS, start: segStartWall)
        writer = nil
        videoInput = nil
        audioInput = nil
        closing = c
        if c.audioInput == nil { finishClosing() }
    }

    private func finishClosing() {
        guard let c = closing else { return }
        closing = nil
        let w = c.writer
        let url = w.outputURL
        let start = c.start
        let duration = CMTimeGetSeconds(CMTimeSubtract(c.endPTS, c.startPTS))
        c.audioInput?.markAsFinished()
        w.endSession(atSourceTime: c.endPTS)
        w.finishWriting { [weak self] in
            guard let self else { return }
            let ok = w.status == .completed
            self.queue.async {
                if ok && duration > 0.1 {
                    self.segments.append(Segment(url: url, start: start, duration: duration))
                    self.segments.sort { $0.start < $1.start }
                    self.prune()
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// Hele wedstrijd: alle beelden vanaf `from` bewaren, tot er een nieuwe wedstrijd begint.
    /// `nil` = terug naar alleen de buffer.
    func keepFootage(from: Date?) {
        queue.async {
            self.keepFrom = from
            self.prune()
        }
    }

    /// Vrije ruimte op de iPhone in GB (wat iOS beschikbaar noemt voor belangrijke bestanden).
    static func freeSpaceGB() -> Double? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return Double(bytes) / 1_000_000_000
    }

    private func prune() {
        let limit = Date().addingTimeInterval(-keepSeconds)
        while let first = segments.first, first.end < limit, keepFrom.map({ first.end < $0 }) ?? true {
            try? FileManager.default.removeItem(at: first.url)
            segments.removeFirst()
        }
    }

    // MARK: - Clip maken

    /// Geeft de clip terug, en of hij nieuw is (false = deze rally was al bewaard).
    /// `replay: true` = een VAR-clip: tijdelijk bestand, niet in de clipslijst en niet in Foto's.
    /// `boards`: welke stand wanneer in beeld moet (seconden vanaf het begin van de clip).
    /// `names`: namen van de teams op het scorebord (leeg = "Wij"/"Zij").
    /// `branded`: scorebord en Ventana-logo in de video branden (bij rally's, niet bij VAR).
    func makeClip(from: Date, to: Date, replay: Bool = false,
                  boards: [(TimeInterval, Board)] = [], names: [String] = [],
                  branded: Bool = false, output: URL? = nil) async throws -> (URL, Bool) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let out = output ?? (replay
            ? FileManager.default.temporaryDirectory.appendingPathComponent("VAR \(UUID().uuidString).mp4")
            : Self.clipsDir.appendingPathComponent("Rally \(formatter.string(from: to)).mp4"))
        // Twee keer ⭐ voor dezelfde rally: niet opnieuw knippen en niet dubbel in Foto's.
        if FileManager.default.fileExists(atPath: out.path) { return (out, false) }

        let all: [Segment] = queue.sync { segments }
        let parts = all.filter { $0.end > from && $0.start < to }.sorted { $0.start < $1.start }
        guard !parts.isEmpty else { throw ClipError.noFootage }

        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipError.failed
        }
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var transform: CGAffineTransform?

        for seg in parts {
            let asset = AVURLAsset(url: seg.url)
            let fileDuration = try await asset.load(.duration).seconds
            let lo = max(0, from.timeIntervalSince(seg.start))
            let hi = min(seg.duration, fileDuration, to.timeIntervalSince(seg.start))
            guard hi - lo > 0.05 else { continue }
            let range = CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                                    end: CMTime(seconds: hi, preferredTimescale: 600))
            if let v = try await asset.loadTracks(withMediaType: .video).first {
                try vTrack.insertTimeRange(range, of: v, at: cursor)
                if transform == nil { transform = try await v.load(.preferredTransform) }
            }
            if let aTrack, let a = try await asset.loadTracks(withMediaType: .audio).first {
                try? aTrack.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        guard cursor.seconds > 0.5 else { throw ClipError.noFootage }
        vTrack.preferredTransform = transform ?? .identity

        // Stand en logo in beeld.
        let overlay: AVVideoComposition? = branded
            ? try await Self.overlayComposition(for: comp, boards: boards, names: names)
            : nil

        // Eerst naar een tijdelijke naam, zodat een half geschreven bestand nooit als "al bewaard" telt.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw ClipError.failed
        }
        if let overlay { export.videoComposition = overlay }
        if #available(iOS 18.0, *) {
            try await export.export(to: tmp, as: .mp4)
        } else {
            export.outputURL = tmp
            export.outputFileType = .mp4
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { c.resume() }
            }
            guard export.status == .completed else {
                try? FileManager.default.removeItem(at: tmp)
                throw export.error ?? ClipError.failed
            }
        }
        if FileManager.default.fileExists(atPath: out.path) {
            try? FileManager.default.removeItem(at: tmp)     // intussen door een andere ⭐ gemaakt
            return (out, false)
        }
        try FileManager.default.moveItem(at: tmp, to: out)
        return (out, true)
    }

    // MARK: - Training

    /// Eén bestand maken van aaneengesloten stukjes vanaf `from`. Zonder opnieuw te comprimeren, dus snel en koel.
    /// Stopt bij een gat in de opname, zodat de tijd in het bestand altijd klopt met de klok.
    /// Geeft nil als er niets (meer) is; `next` is het punt waar het volgende bestand begint.
    func exportPart(from: Date, to: Date?, output: URL) async throws -> (start: Date, duration: Double, next: Date)? {
        let all: [Segment] = queue.sync { segments }
        let list = all.filter { $0.end > from.addingTimeInterval(0.05) && $0.start < (to ?? .distantFuture) }
            .sorted { $0.start < $1.start }
        guard let first = list.first else { return nil }
        var run = [first]
        for seg in list.dropFirst() {
            guard let last = run.last, seg.start.timeIntervalSince(last.end) < 0.3 else { break }
            run.append(seg)
        }

        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipError.failed
        }
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var transform: CGAffineTransform?
        for seg in run {
            let asset = AVURLAsset(url: seg.url)
            let range = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
            guard range.duration.seconds > 0.05,
                  let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            try vTrack.insertTimeRange(range, of: v, at: cursor)
            if transform == nil { transform = try await v.load(.preferredTransform) }
            if let aTrack, let a = try await asset.loadTracks(withMediaType: .audio).first {
                try? aTrack.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        guard cursor.seconds > 0.1, let last = run.last else { throw ClipError.failed }
        vTrack.preferredTransform = transform ?? .identity
        try await Self.export(comp, preset: AVAssetExportPresetPassthrough, to: output)
        return (first.start, cursor.seconds, last.end)
    }

    /// Schrijft een samenstelling naar een mp4-bestand. Een bestaand bestand wordt vervangen.
    static func export(_ asset: AVAsset, preset: String, to out: URL) async throws {
        try? FileManager.default.removeItem(at: out)
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { throw ClipError.failed }
        if #available(iOS 18.0, *) {
            try await export.export(to: out, as: .mp4)
        } else {
            export.outputURL = out
            export.outputFileType = .mp4
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { c.resume() }
            }
            guard export.status == .completed else { throw export.error ?? ClipError.failed }
        }
    }

    /// Zuinig filmen met 30 beeldjes per seconde: minder warmte, accu en opslag bij een lange training.
    func setPowerSaver(_ on: Bool) {
        queue.async {
            guard let device = self.device, self.sportsFormat else { return }
            self.targetFPS = on ? 30 : 60
            self.adjustFrameRate(for: device.systemPressureState.level)
        }
    }

    private func post(_ text: String) {
        DispatchQueue.main.async { self.message = text }
    }

    // MARK: - Hoogtepuntenfilm

    /// Plakt clips achter elkaar tot één video. De clips hebben het scorebord al in beeld.
    static func makeReel(from urls: [URL], to out: URL) async throws {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipError.failed
        }
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var transform: CGAffineTransform?
        for url in urls {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration.seconds > 0.2 else { continue }
            let range = CMTimeRange(start: .zero, duration: duration)
            guard let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            try vTrack.insertTimeRange(range, of: v, at: cursor)
            if transform == nil { transform = try await v.load(.preferredTransform) }
            if let aTrack, let a = try await asset.loadTracks(withMediaType: .audio).first {
                try? aTrack.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, duration)
        }
        guard cursor.seconds > 0.5 else { throw ClipError.noFootage }
        vTrack.preferredTransform = transform ?? .identity

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw ClipError.failed
        }
        if #available(iOS 18.0, *) {
            try await export.export(to: tmp, as: .mp4)
        } else {
            export.outputURL = tmp
            export.outputFileType = .mp4
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { c.resume() }
            }
            guard export.status == .completed else {
                try? FileManager.default.removeItem(at: tmp)
                throw export.error ?? ClipError.failed
            }
        }
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: tmp, to: out)
    }
}

// MARK: - Stand en logo in de video

/// De standen die over de video komen, met het moment (seconden in de clip) waarop ze beginnen.
/// Het plaatje wordt pas getekend als het nodig is, en alleen het laatste blijft bewaard.
/// Zo past ook een hele wedstrijd (honderden standen) in het geheugen.
private final class OverlayFrames: @unchecked Sendable {
    var states: [(start: Double, board: Board?)] = []
    var render: ((Board?) -> CIImage?)?
    private var cache: (index: Int, image: CIImage?)?
    private let lock = NSLock()

    func image(at t: Double) -> CIImage? {
        guard !states.isEmpty else { return nil }
        let index = states.lastIndex { $0.start <= t } ?? 0
        lock.lock()
        defer { lock.unlock() }
        if let cache, cache.index == index { return cache.image }
        let image = render?(states[index].board)
        cache = (index, image)
        return image
    }
}

extension CameraRecorder {
    /// Legt het scorebord (linksboven) en het Ventana-logo (rechtsboven) over de clip.
    /// Per stand wordt vooraf één plaatje getekend; tijdens het exporteren komt het juiste plaatje
    /// over elk beeldje. Zo staat alles altijd rechtop, ook als de iPhone andersom ligt.
    fileprivate static func overlayComposition(for asset: AVAsset, boards: [(TimeInterval, Board)],
                                               names: [String]) async throws -> AVVideoComposition {
        let frames = OverlayFrames()
        let composition = try await AVVideoComposition.videoComposition(with: asset) { request in
            let source = request.sourceImage
            guard let overlay = frames.image(at: request.compositionTime.seconds) else {
                request.finish(with: source, context: nil)
                return
            }
            let placed = overlay.transformed(by: CGAffineTransform(translationX: source.extent.minX,
                                                                   y: source.extent.minY))
            request.finish(with: placed.composited(over: source).cropped(to: source.extent), context: nil)
        }

        var size = composition.renderSize
        if size.width < 2 || size.height < 2 { size = CGSize(width: 1920, height: 1080) }

        let labels = [0, 1].map { i -> String in
            let name = i < names.count ? names[i].trimmingCharacters(in: .whitespaces) : ""
            return name.isEmpty ? (i == 0 ? String(localized: "Us") : String(localized: "Them")) : name
        }
        var states: [(start: Double, board: Board?)] = [(start: 0, board: nil)]
        if !boards.isEmpty {
            states = boards.map { (start: max(0, $0.0), board: Optional($0.1)) }
        }
        frames.states = states
        let renderSize = size
        frames.render = { board in renderOverlay(size: renderSize, board: board, names: labels) }
        return composition
    }

    /// Eén plaatje zo groot als de video, doorzichtig, met het scorebord en het logo erop.
    private static func renderOverlay(size: CGSize, board: Board?, names: [String]) -> CIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let picture = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let h = min(size.width, size.height)
            let margin = h * 0.04

            if TrainingSettings.on("feature.logo") {
            // Logo rechtsboven: het Λ°-teken met VENTANA ernaast, met een zachte schaduw.
            let markH = h * 0.055
            let s = markH / 112                       // het teken is 178,25 × 112 groot
            let markW = 178.25 * s
            let wordFont = UIFont.systemFont(ofSize: markH * 0.6, weight: .light)
            let word = NSAttributedString(string: "VENTANA", attributes: [
                .font: wordFont, .foregroundColor: UIColor.white, .kern: markH * 0.1,
            ])
            let wordSize = word.size()
            let gap = markH * 0.2
            let x0 = size.width - margin - (markW + gap + wordSize.width)
            let y0 = margin
            cg.saveGState()
            cg.setShadow(offset: .zero, blur: h * 0.012, color: UIColor.black.withAlphaComponent(0.6).cgColor)
            drawMark(origin: CGPoint(x: x0, y: y0), scale: s)
            word.draw(at: CGPoint(x: x0 + markW + gap, y: y0 + (markH - wordSize.height) / 2))
            cg.restoreGState()
            }

            guard let board, TrainingSettings.on("feature.scoreboard") else { return }
            drawScoreboard(board, names: names, at: CGPoint(x: margin, y: margin), unit: h, in: cg)
        }
        guard let image = picture.cgImage else { return nil }
        return CIImage(cgImage: image)
    }

    /// Scorebord zoals bij Premier Padel: twee regels (één per team) met "LINKS / RECHTS",
    /// serveerballetje, afgeronde sets in witte vakjes, de lopende set grijs en de punten in rood.
    /// Een lange naam wordt eerst smaller gezet en pas als laatste redmiddel afgekapt.
    private static func drawScoreboard(_ board: Board, names: [String], at origin: CGPoint,
                                       unit h: CGFloat, in cg: CGContext) {
        let rowH = h * 0.062
        let fontSize = rowH * 0.62
        let nameFont = UIFont.systemFont(ofSize: fontSize, weight: .bold, width: .condensed)
        let numFont = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .heavy)
        let pointRed = UIColor(red: 0xF0 / 255, green: 0x3A / 255, blue: 0x5F / 255, alpha: 1)
        let ballColor = UIColor(red: 0xDD / 255, green: 0xF2 / 255, blue: 0x3C / 255, alpha: 1)
        let accent = UIColor(red: 0xF5 / 255, green: 0xC5 / 255, blue: 0x42 / 255, alpha: 1)   // Ventana-goud
        let pad = rowH * 0.3
        let ball = rowH * 0.3
        let cellW = rowH * 0.8
        let gap = rowH * 0.06
        let inset = rowH * 0.1

        func text(_ string: String, _ font: UIFont, _ color: UIColor = .white) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        }

        // Naam passend maken: eerst kleiner (tot 72 %), dan pas afkappen met "…".
        let maxNameW = h * 0.66
        func fitted(_ string: String, color: UIColor) -> NSAttributedString {
            let full = text(string, nameFont, color)
            let width = full.size().width
            guard width > maxNameW else { return full }
            let smaller = UIFont.systemFont(ofSize: fontSize * max(0.72, maxNameW / width),
                                            weight: .bold, width: .condensed)
            let shrunk = text(string, smaller, color)
            if shrunk.size().width <= maxNameW { return shrunk }
            var cut = string
            while cut.count > 1, text(cut + "…", smaller).size().width > maxNameW { cut.removeLast() }
            return text(cut.trimmingCharacters(in: .whitespaces) + "…", smaller, color)
        }
        let shown = [0, 1].map { team in
            fitted(names[team].uppercased(), color: board.winner == team ? accent : .white)
        }
        let nameW = max(shown.map { $0.size().width }.max() ?? 0, rowH * 2)

        let setCols = board.sets.count
        let live = board.winner == nil
        let ptsW = max(rowH * 1.2, [0, 1].map { text(board.pts[$0], numFont).size().width }.max()! + pad)
        let cells = CGFloat(setCols + (live ? 1 : 0))
        let width = pad + ball + pad * 0.7 + nameW + pad
            + cells * (cellW + gap) + (live ? ptsW + gap : 0) + pad * 0.6
        let box = CGRect(x: origin.x, y: origin.y, width: width, height: rowH * 2)

        // Achtergrond
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: h * 0.01, color: UIColor.black.withAlphaComponent(0.45).cgColor)
        UIColor(red: 0.07, green: 0.06, blue: 0.10, alpha: 0.86).setFill()
        UIBezierPath(roundedRect: box, cornerRadius: rowH * 0.16).fill()
        cg.restoreGState()
        UIColor.white.withAlphaComponent(0.10).setFill()
        UIBezierPath(rect: CGRect(x: box.minX + pad, y: box.midY - 0.5, width: nameW + ball + pad * 1.7, height: 1)).fill()

        for team in 0...1 {
            let y = box.minY + CGFloat(team) * rowH
            let won = board.winner == team
            func centered(_ s: NSAttributedString, in rect: CGRect) {
                let size = s.size()
                s.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            }
            var x = box.minX + pad

            // Serveert (geel balletje) of winnaar (beker)
            if won {
                centered(text("🏆", UIFont.systemFont(ofSize: fontSize * 0.75)),
                         in: CGRect(x: x - ball * 0.4, y: y, width: ball * 1.8, height: rowH))
            } else if board.server == team {
                ballColor.setFill()
                UIBezierPath(ovalIn: CGRect(x: x, y: y + (rowH - ball) / 2, width: ball, height: ball)).fill()
            }
            x += ball + pad * 0.7

            let name = shown[team]
            name.draw(at: CGPoint(x: x, y: y + (rowH - name.size().height) / 2))
            x += nameW + pad

            // Afgeronde sets: wit vakje met donkere cijfers; verloren set iets grijzer.
            for set in board.sets {
                let mine = set[team], theirs = set[1 - team]
                let cell = CGRect(x: x, y: y + inset, width: cellW, height: rowH - inset * 2)
                UIColor.white.withAlphaComponent(mine > theirs ? 1 : 0.78).setFill()
                UIBezierPath(roundedRect: cell, cornerRadius: rowH * 0.06).fill()
                centered(text("\(mine)", numFont, UIColor(white: 0.08, alpha: 1)), in: cell)
                x += cellW + gap
            }
            guard live else { continue }
            // Lopende set: grijs vakje
            let gamesCell = CGRect(x: x, y: y + inset, width: cellW, height: rowH - inset * 2)
            UIColor(white: 0.42, alpha: 1).setFill()
            UIBezierPath(roundedRect: gamesCell, cornerRadius: rowH * 0.06).fill()
            centered(text("\(board.games[team])", numFont), in: gamesCell)
            x += cellW + gap
            // Punten: rood op donker
            let ptsCell = CGRect(x: x, y: y + inset, width: ptsW, height: rowH - inset * 2)
            UIColor(white: 0, alpha: 0.35).setFill()
            UIBezierPath(roundedRect: ptsCell, cornerRadius: rowH * 0.06).fill()
            centered(text(board.pts[team], numFont, pointRed), in: ptsCell)
        }

        // Label onder het bord: tiebreak of Star Point
        let tag = board.winner != nil ? nil
            : board.star ? String(localized: "STAR POINT")
            : board.tb ? String(localized: "TIEBREAK") : nil
        if let tag {
            let label = text(tag, UIFont.systemFont(ofSize: fontSize * 0.7, weight: .heavy, width: .condensed), .white)
            let ls = label.size()
            let tagBox = CGRect(x: box.minX, y: box.maxY + rowH * 0.12,
                                width: ls.width + pad * 1.6, height: ls.height + pad * 0.5)
            pointRed.setFill()
            UIBezierPath(roundedRect: tagBox, cornerRadius: rowH * 0.08).fill()
            label.draw(at: CGPoint(x: tagBox.minX + pad * 0.8, y: tagBox.minY + pad * 0.25))
        }
    }

    /// Het Λ°-teken uit Logo/ventana-mark-zwart.svg, in wit.
    private static func drawMark(origin: CGPoint, scale s: CGFloat) {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * s, y: origin.y + y * s) }
        let lambda = UIBezierPath()
        lambda.move(to: p(10, 101.75))
        lambda.addLine(to: p(54.238, 28.75))
        lambda.addLine(to: p(65.762, 28.75))
        lambda.addLine(to: p(110, 101.75))
        lambda.addLine(to: p(95, 101.75))
        lambda.addLine(to: p(60, 43.996))
        lambda.addLine(to: p(25, 101.75))
        lambda.close()
        UIColor.white.setFill()
        lambda.fill()

        let r = 16.25 * s
        let ring = UIBezierPath(ovalIn: CGRect(x: origin.x + 148.5 * s - r, y: origin.y + 29.75 * s - r,
                                               width: r * 2, height: r * 2))
        ring.lineWidth = 7 * s
        UIColor.white.setStroke()
        ring.stroke()
    }
}
