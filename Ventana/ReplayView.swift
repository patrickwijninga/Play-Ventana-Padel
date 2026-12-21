import SwiftUI
import AVFoundation

/// VAR: de laatste seconden terugkijken, vertraagd en beeld voor beeld.
/// Met twee camera's lopen beide hoeken gelijk op: één schuif, één snelheid.
@MainActor
final class ReplayController: ObservableObject {
    let players: [AVPlayer]
    @Published var time: Double = 0
    @Published var duration: Double = 1
    @Published var playing = false
    @Published var rate: Float = 0.5
    private var observer: Any?

    init(urls: [URL]) {
        players = urls.map { AVPlayer(url: $0) }
        players.forEach { $0.actionAtItemEnd = .pause }
        if let first = players.first {
            observer = first.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.time = t.seconds
                    if self.playing, t.seconds >= self.duration - 0.03 { self.playing = false }
                }
            }
            Task {
                if let asset = first.currentItem?.asset,
                   let d = try? await asset.load(.duration), d.seconds.isFinite {
                    self.duration = max(d.seconds, 0.1)
                }
                self.play()      // meteen vertraagd afspelen
            }
        }
    }

    func cleanUp() {
        if let observer, let first = players.first { first.removeTimeObserver(observer) }
        observer = nil
        players.forEach { $0.pause() }
    }

    func play() {
        if time >= duration - 0.05 { seek(to: 0) }
        players.forEach { $0.playImmediately(atRate: rate) }
        playing = true
    }

    func pause() {
        players.forEach { $0.pause() }
        playing = false
    }

    func toggle() { playing ? pause() : play() }

    func seek(to seconds: Double) {
        let t = CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600)
        players.forEach { $0.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) }
        time = t.seconds
    }

    func step(_ frames: Int) {
        pause()
        players.forEach { $0.currentItem?.step(byCount: frames) }
    }

    func setRate(_ r: Float) {
        rate = r
        if playing { players.forEach { $0.rate = r } }
    }
}

struct ReplayView: View {
    let title: String
    let angles: [(name: String, url: URL)]
    var onClose: () -> Void

    @StateObject private var controller: ReplayController

    init(title: String, angles: [(name: String, url: URL)], onClose: @escaping () -> Void) {
        self.title = title
        self.angles = angles
        self.onClose = onClose
        _controller = StateObject(wrappedValue: ReplayController(urls: angles.map { $0.url }))
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if angles.count > 1 {
                    ShareLink(items: angles.map { $0.url }) { Image(systemName: "square.and.arrow.up") }
                } else if let url = angles.first?.url {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                }
                Button { onClose() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2)
                }
                .accessibilityLabel(Text("Close"))
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { videos }
                VStack(spacing: 8) { videos }
            }
            .frame(maxHeight: .infinity)

            controls
        }
        .padding()
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .onDisappear { controller.cleanUp() }
    }

    @ViewBuilder private var videos: some View {
        ForEach(Array(angles.enumerated()), id: \.offset) { index, angle in
            ZStack(alignment: .topLeading) {
                PlayerLayerView(player: controller.players[index])
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(Color(white: 0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                if angles.count > 1 {
                    Text(angle.name)
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Slider(value: Binding(get: { controller.time },
                                  set: { controller.pause(); controller.seek(to: $0) }),
                   in: 0...max(controller.duration, 0.1))
                .tint(.purple)

            HStack(spacing: 18) {
                Button { controller.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                    .accessibilityLabel(Text("Previous frame"))
                Button { controller.toggle() } label: {
                    Image(systemName: controller.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 44))
                }
                .accessibilityLabel(Text(controller.playing ? "Pause" : "Play"))
                Button { controller.step(1) } label: { Image(systemName: "forward.frame.fill") }
                    .accessibilityLabel(Text("Next frame"))

                Picker("Speed", selection: Binding(get: { controller.rate }, set: { controller.setRate($0) })) {
                    Text("¼×").tag(Float(0.25))
                    Text("½×").tag(Float(0.5))
                    Text("1×").tag(Float(1))
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }
            .font(.title2)
        }
    }
}

/// Kaal videobeeld zonder de standaard-bediening van iOS.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> View {
        let view = View()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: View, context: Context) {
        uiView.playerLayer.player = player
    }
}
