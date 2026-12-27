import SwiftUI

/// The prototype's drawings are SVG paths, kept as they are: this reads the part of SVG they use
/// (M L H V C S Q T A Z, absolute and relative, numbers stuck together). Each is read once.
enum Trazo {
    private static var leidos: [String: Path] = [:]

    static func path(_ d: String) -> Path {
        if let p = leidos[d] { return p }
        let p = leer(d)
        leidos[d] = p
        return p
    }

    nonisolated static func leer(_ d: String) -> Path {
        var p = Path()
        var s = Lector(d)
        var orden: UInt8 = 0
        var ultimoControl: (CGPoint, cubica: Bool)?
        while let siguiente = s.orden(tras: orden) {
            orden = siguiente
            let rel = orden >= 0x61
            let o = p.currentPoint ?? .zero
            let base = rel ? o : .zero
            func punto() -> CGPoint? {
                guard let x = s.numero(), let y = s.numero() else { return nil }
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            func reflejo(cubica: Bool) -> CGPoint {
                guard let (c, k) = ultimoControl, k == cubica else { return o }
                return CGPoint(x: 2 * o.x - c.x, y: 2 * o.y - c.y)
            }
            var control: (CGPoint, cubica: Bool)?
            switch UInt8(orden & 0xDF) {
            case UInt8(ascii: "M"):
                guard let a = punto() else { return p }
                p.move(to: a)
                orden = rel ? UInt8(ascii: "l") : UInt8(ascii: "L") // more pairs are lines
            case UInt8(ascii: "L"): guard let a = punto() else { return p }; p.addLine(to: a)
            case UInt8(ascii: "H"): guard let x = s.numero() else { return p }; p.addLine(to: CGPoint(x: base.x + x, y: o.y))
            case UInt8(ascii: "V"): guard let y = s.numero() else { return p }; p.addLine(to: CGPoint(x: o.x, y: base.y + y))
            case UInt8(ascii: "C"):
                guard let a = punto(), let b = punto(), let c = punto() else { return p }
                p.addCurve(to: c, control1: a, control2: b)
                control = (b, true)
            case UInt8(ascii: "S"):
                let a = reflejo(cubica: true)
                guard let b = punto(), let c = punto() else { return p }
                p.addCurve(to: c, control1: a, control2: b)
                control = (b, true)
            case UInt8(ascii: "Q"):
                guard let a = punto(), let b = punto() else { return p }
                p.addQuadCurve(to: b, control: a)
                control = (a, false)
            case UInt8(ascii: "T"):
                let a = reflejo(cubica: false)
                guard let b = punto() else { return p }
                p.addQuadCurve(to: b, control: a)
                control = (a, false)
            case UInt8(ascii: "A"):
                guard let rx = s.numero(), let ry = s.numero(), s.numero() != nil, let grande = s.bandera(), let giro = s.bandera(),
                      let b = punto() else { return p }
                arco(&p, de: o, a: b, rx: abs(rx), ry: abs(ry), grande: grande, horario: giro)
            case UInt8(ascii: "Z"): p.closeSubpath()
            default: return p
            }
            ultimoControl = control
        }
        return p
    }

    /// SVG's arc by its ends, never tilted (none of the drawings is).
    nonisolated private static func arco(_ p: inout Path, de a: CGPoint, a b: CGPoint, rx: Double, ry: Double, grande: Bool, horario: Bool) {
        guard rx > 0, ry > 0, a != b else { p.addLine(to: b); return }
        // On a circle of radius 1: scale by the radii, find the centre, go back.
        let u = CGPoint(x: a.x / rx, y: a.y / ry), v = CGPoint(x: b.x / rx, y: b.y / ry)
        let dx = v.x - u.x, dy = v.y - u.y, d = (dx * dx + dy * dy).squareRoot()
        let k = max(1, d / 2) // radii too short grow until they reach
        let h = max(0, k * k - d * d / 4).squareRoot() * (grande == horario ? -1 : 1)
        let c = CGPoint(x: (u.x + v.x) / 2 - dy / d * h, y: (u.y + v.y) / 2 + dx / d * h)
        let inicio = atan2(u.y - c.y, u.x - c.x), fin = atan2(v.y - c.y, v.x - c.x)
        var giro = fin - inicio
        if horario, giro < 0 { giro += 2 * .pi }
        if !horario, giro > 0 { giro -= 2 * .pi }
        let n = max(1, Int((abs(giro) / (.pi / 2)).rounded(.up))), paso = giro / Double(n), t = 4 / 3 * tan(paso / 4)
        func en(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: (c.x + x * k) * rx, y: (c.y + y * k) * ry) }
        for i in 0..<n {
            let g = inicio + paso * Double(i), f = g + paso
            p.addCurve(to: i == n - 1 ? b : en(cos(f), sin(f)), control1: en(cos(g) - t * sin(g), sin(g) + t * cos(g)),
                       control2: en(cos(f) + t * sin(f), sin(f) - t * cos(f)))
        }
    }

    nonisolated private struct Lector {
        private let s: [UInt8]
        private var i = 0
        init(_ d: String) { s = Array(d.utf8) }

        private mutating func salta() { while i < s.count, s[i] == 0x20 || s[i] == 0x2C || s[i] == 0x0A { i += 1 } }

        /// The next command, or the last one again if a number follows.
        mutating func orden(tras: UInt8) -> UInt8? {
            salta()
            guard i < s.count else { return nil }
            if s[i] >= 0x41 { i += 1; return s[i - 1] }
            return tras == 0 || tras & 0xDF == UInt8(ascii: "Z") ? nil : tras
        }

        mutating func numero() -> Double? {
            salta()
            let a = i
            var punto = false
            if i < s.count, s[i] == 0x2D || s[i] == 0x2B { i += 1 }
            while i < s.count, (0x30...0x39).contains(s[i]) || (s[i] == 0x2E && !punto) {
                if s[i] == 0x2E { punto = true }
                i += 1
            }
            return Double(String(decoding: s[a..<i], as: UTF8.self))
        }

        /// An arc's flag is one digit, and the next number may be stuck to it.
        mutating func bandera() -> Bool? {
            salta()
            guard i < s.count, s[i] == 0x30 || s[i] == 0x31 else { return nil }
            i += 1
            return s[i - 1] == 0x31
        }
    }
}
