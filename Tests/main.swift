// Losse test van het rekenwerk, zonder iPhone: swiftc Tests/main.swift VentanaWatch/StrokeCore.swift
import Foundation

var failed = 0
func check(_ name: String, _ ok: Bool) { print((ok ? "ok   " : "FOUT ") + name); if !ok { failed += 1 } }

/// Nagebootste zwaai: draaisnelheid als klokvorm, met een schok op het raakmoment.
func swing(yaw: Double, peak: Double, elevation: Double, width: Double, impact: Double, axis: Double = 1) -> [MotionSample] {
    let up = SIMD3(elevation * axis, 0, (1 - elevation * elevation).squareRoot())
    return (0..<300).map { i in
        let t = Double(i) / 100
        let g = exp(-pow((t - 1.5) / width, 2)) * peak
        let shock = i == 152 ? impact : 0
        return MotionSample(t: t, rot: up * (yaw * g), acc: SIMD3(shock, 0, 0), grav: up * -1)
    }
}
func run(_ samples: [MotionSample], left: Bool = false, axis: Double = 1) -> [DetectedStroke] {
    var d = StrokeDetector(); d.leftHanded = left; d.handAxis = axis
    return samples.compactMap { d.add($0) }
}
func kind(_ s: [DetectedStroke]) -> StrokeKind? { s.count == 1 ? s[0].kind : nil }

check("forehand", kind(run(swing(yaw: 1, peak: 15, elevation: 0, width: 0.15, impact: 3))) == .forehand)
check("backhand", kind(run(swing(yaw: -1, peak: 15, elevation: 0, width: 0.15, impact: 3))) == .backhand)
check("linkshandig draait om", kind(run(swing(yaw: -1, peak: 15, elevation: 0, width: 0.15, impact: 3), left: true)) == .forehand)
check("forehand volley", kind(run(swing(yaw: 1, peak: 10, elevation: 0, width: 0.07, impact: 3))) == .forehandVolley)
check("smash", kind(run(swing(yaw: 1, peak: 22, elevation: 0.8, width: 0.12, impact: 4))) == .smash)
check("bandeja", kind(run(swing(yaw: 1, peak: 12, elevation: 0.8, width: 0.15, impact: 3))) == .bandeja)
check("Watch andersom om de pols", kind(run(swing(yaw: 1, peak: 22, elevation: 0.8, width: 0.12, impact: 4, axis: -1), axis: -1)) == .smash)
check("lopen telt niet", run(swing(yaw: 1, peak: 4, elevation: 0, width: 0.2, impact: 0.5)).isEmpty)
check("zachte blokvolley met schok", run(swing(yaw: 1, peak: 6.5, elevation: 0, width: 0.07, impact: 3.5)).count == 1)
check("zelfde zwaai zonder schok telt niet", run(swing(yaw: 1, peak: 6.5, elevation: 0, width: 0.07, impact: 0)).isEmpty)
let one = run(swing(yaw: 1, peak: 15, elevation: 0, width: 0.15, impact: 3))
check("tijdstip klopt", one.first.map { abs($0.t - 1.5) < 0.02 } ?? false)
let a = swing(yaw: 1, peak: 15, elevation: 0, width: 0.1, impact: 3)
let b = swing(yaw: -1, peak: 15, elevation: 0, width: 0.1, impact: 3).map { s -> MotionSample in var s = s; s.t += 3; return s }
check("twee slagen achter elkaar", run(a + b).map(\.kind) == [.forehand, .backhand])

print(failed == 0 ? "Alles goed" : "\(failed) fout")
exit(failed == 0 ? 0 : 1)
