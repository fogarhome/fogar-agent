import AppKit
import SwiftUI

/// The colour of a real lamp, in linear RGB (the approved prototype's sums, as they are there).
nonisolated enum ColorLuz {
    typealias C = SIMD3<Double>

    static func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    static func gam(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }
    static func luminancia(_ c: C) -> Double { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
    private static func norma(_ c: C) -> C { c / max(c.max(), 1e-6) }

    private static func cuerpoNegro(_ kelvin: Double) -> C {
        let k = kelvin / 100
        let r = k <= 66 ? 255 : 329.7 * pow(k - 60, -0.1332)
        let g = k <= 66 ? 99.47 * log(k) - 161.12 : 288.12 * pow(k - 60, -0.0755)
        let b = k >= 66 ? 255 : k <= 19 ? 0 : 138.52 * log(k - 10) - 305.04
        return C(r, g, b).conCada { lin($0.acotado(0, 255) / 255) }
    }
    private static let blanco = cuerpoNegro(5000)

    static func kelvin(_ k: Double) -> C { norma(cuerpoNegro(k) / blanco) }
    static let calida = norma(C(1, 0.84, 0.64))

    /// sRGB 0…1 of a hue (0…360) and how vivid it is (0…1).
    static func rgb(tono: Double, viveza: Double) -> [Double] {
        [5.0, 3, 1].map { n in
            let k = (n + tono / 60).truncatingRemainder(dividingBy: 6)
            return 1 - viveza * max(0, min(k, 4 - k, 1))
        }
    }

    /// Hue (0…360) and vividness (0…1) of an sRGB colour in 0…255.
    static func tonoViveza(_ c: [Double]) -> (tono: Double, viveza: Double) {
        guard c.count == 3, let a = c.max(), let b = c.min(), a > 0, a > b else { return (0, 0) }
        let d = a - b
        let h = a == c[0] ? (c[1] - c[2]) / d : a == c[1] ? (c[2] - c[0]) / d + 2 : (c[0] - c[1]) / d + 4
        return ((h * 60 + 360).truncatingRemainder(dividingBy: 360), d / a)
    }

    static func nombre(kelvin k: Double) -> String { k < 3300 ? "cálida" : k < 5000 ? "neutra" : "fría" }
    static func nombre(tono: Double) -> String {
        ["roja", "naranja", "amarilla", "lima", "verde", "verde agua", "turquesa", "azul cielo", "azul", "violeta", "magenta",
         "rosa"][Int((tono / 30).rounded()) % 12]
    }

    static func color(_ c: C) -> Color {
        Color(.sRGB, red: gam(c.x.acotado(0, 1)), green: gam(c.y.acotado(0, 1)), blue: gam(c.z.acotado(0, 1)))
    }
}

private nonisolated extension SIMD3<Double> {
    func conCada(_ f: (Double) -> Double) -> Self { Self(f(x), f(y), f(z)) }
}

/// A lit lamp as its card paints it: the cloth takes the lamp's own colour and brightness, and the
/// ink on it is black or white, whichever reads. The luminance is held on the ink's side everywhere
/// (4.5:1 under the cable, where the words are; 3:1 above it, where only the drawing is).
nonisolated struct PanoLuz: Hashable, Sendable {
    let color: SIMD3<Double>
    let nivel: Double
    private let viveza: Double

    init(_ e: Entidad) {
        let regulable = e.regulable
        nivel = regulable ? (e.brilloPct ?? 50) / 100 : 0.5
        if e.enColor, let c = e.atr.rgb {
            let (h, s) = ColorLuz.tonoViveza(c)
            let r = ColorLuz.rgb(tono: h, viveza: s)
            color = ColorLuz.C(ColorLuz.lin(r[0]), ColorLuz.lin(r[1]), ColorLuz.lin(r[2])) * 0.985 + 0.015
            viveza = 1 + s * 0.9
        } else {
            color = e.conBlanco || e.conColor ? ColorLuz.kelvin((e.atr.kelvin ?? 3000).acotado(1000, 12000)) : ColorLuz.calida
            viveza = 1
        }
    }

    private static let techo = 0.176, suelo = 0.189
    private var fuerza: Double { (0.055 + 2.5 * pow(nivel, 1.9)) * viveza }
    private var media: Double {
        ColorLuz.luminancia(ColorLuz.C(1 - exp(-color.x * fuerza), 1 - exp(-color.y * fuerza), 1 - exp(-color.z * fuerza)))
    }
    /// Dark ink: the cloth is bright.
    var tintaOscura: Bool { media > (Self.techo * Self.suelo).squareRoot() }
    static let tintaNegra = 0x050708 as UInt32
    @MainActor var tinta: Color { tintaOscura ? Color(hex: Self.tintaNegra) : .white }
    /// The lampshade, seen lit.
    var luce: Color { ColorLuz.color(color * 0.55 + 0.45) }
    var pantalla: Double { 0.35 + 0.6 * nivel }
    /// How much of it reaches the room around the card.
    var derrame: Double { 0.05 + 0.2 * pow(nivel, 1.6) }

    /// The cloth's pixels (RGBA), one for every 3 pt. `foco`: where the lamp hangs, in points.
    func pixeles(ancho: Double, alto: Double, foco: CGPoint) -> (w: Int, h: Int, rgba: [UInt8]) {
        let w = max(1, Int((ancho / 3).rounded(.up))), h = max(1, Int((alto / 3).rounded(.up)))
        var px = [UInt8](repeating: 255, count: w * h * 4)
        let m = media, X = fuerza, osc = tintaOscura
        var azar: UInt32 = 11 // the grain that hides the steps of a soft gradient
        px.withUnsafeMutableBufferPointer { d in
            var p = 0
            for y in 0..<h {
                let u = ((alto - 66 - Double(y) * 3) / 28).acotado(0, 1)
                let MA = Self.techo + (0.286 - Self.techo) * u, MI = Self.suelo + (0.109 - Self.suelo) * u
                let lim = max(0.0001, osc ? log(m / MI) : log(MA / m)), k = min(1, lim / 0.55)
                for x in 0..<w {
                    let dx = (Double(x) * 3 - foco.x) / (56 + ancho * 0.24), dy = (Double(y) * 3 - foco.y) / (46 + alto * 0.26)
                    let g = 0.3 + 0.34 * nivel + 1.15 * exp(-(dx * dx + dy * dy))
                    var c = ColorLuz.C(1 - exp(-color.x * X * g), 1 - exp(-color.y * X * g), 1 - exp(-color.z * X * g))
                    let l = ColorLuz.luminancia(c)
                    var q = log(l / m)
                    q = osc ? (q < 0 ? -lim * (1 - exp(q / lim)) : q * k) : (q > 0 ? lim * (1 - exp(-q / lim)) : q * k)
                    var y1 = m * exp(q)
                    y1 = osc ? max(MI, y1) : min(MA, y1)
                    c *= y1 / l
                    let M = c.max()
                    if M > 1 {
                        c /= M
                        let a = ColorLuz.luminancia(c), t = (y1 - a) / (1 - a)
                        c += (1 - c) * t
                    }
                    azar = azar &* 1_664_525 &+ 1_013_904_223
                    let z = Double(azar >> 16) / 65535 - 0.5
                    d[p] = UInt8((ColorLuz.gam(c.x) * 255 + z).rounded().acotado(0, 255))
                    d[p + 1] = UInt8((ColorLuz.gam(c.y) * 255 + z).rounded().acotado(0, 255))
                    d[p + 2] = UInt8((ColorLuz.gam(c.z) * 255 + z).rounded().acotado(0, 255))
                    p += 4
                }
            }
        }
        return (w, h, px)
    }

    func imagen(ancho: Double, alto: Double, foco: CGPoint) -> CGImage? {
        let (w, h, px) = pixeles(ancho: ancho, alto: alto, foco: foco)
        guard let datos = CGDataProvider(data: Data(px) as CFData), let s = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: s,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: datos,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
