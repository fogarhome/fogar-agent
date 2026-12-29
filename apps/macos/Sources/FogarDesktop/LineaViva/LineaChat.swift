import AppKit
import SwiftUI

/// Fogar's line in a chat (the approved prototype): it runs along the floor, climbs around the
/// box and goes on. It says the chat's state with its shape: a door for each permission that waits,
/// a cut when there is no connection. In a new chat it comes in through the wall, ties the F's loop
/// and closes the box. Pure geometry, y down, in the points of the chat's pane.
struct TrazoChat: Equatable {
    var ancho: CGFloat
    /// The text box.
    var caja: CGRect
    var puertas = 0
    var rota = false
    var nueva = false

    /// The doors that show behind the first; the rest are in the card's count.
    static let maxPuertas = 5
    static let esquina: CGFloat = 14
    private static let suelo: CGFloat = 9
    /// Door: from the box's left edge, its width and its height.
    static let puerta = CGRect(x: 26, y: 0, width: 56, height: 94)
    /// Where the cut falls along the top of the box.
    private var corteX: CGFloat { caja.minX + caja.width * 0.62 }

    /// The solid line (all of it, or up to the cut).
    var entera: CGPath {
        let p = CGMutablePath()
        let (a, b, t, f) = (caja.minX, caja.maxX, caja.minY, caja.maxY)
        if nueva {
            entrada(p)
            vuelta(p)
            return p
        }
        p.move(to: .init(x: 0, y: f))
        p.addLine(to: .init(x: a - Self.suelo, y: f))
        p.addQuadCurve(to: .init(x: a, y: f - Self.suelo), control: .init(x: a, y: f))
        p.addLine(to: .init(x: a, y: t + Self.esquina))
        p.addQuadCurve(to: .init(x: a + Self.esquina, y: t), control: .init(x: a, y: t))
        if rota {
            p.addLine(to: .init(x: corteX - 9, y: t))
            return p
        }
        if puertas > 0 { abrePuerta(p) }
        baja(p, b, t, f)
        return p
    }

    /// What the line stands on: the box and the floor are one piece, down to the window's edge.
    func tierra(alto: CGFloat) -> CGPath? {
        guard !nueva else { return nil }
        let p = CGMutablePath()
        p.addPath(TrazoChat(ancho: ancho, caja: caja).entera)
        p.addLine(to: .init(x: ancho, y: alto))
        p.addLine(to: .init(x: 0, y: alto))
        p.closeSubpath()
        return p
    }

    /// Past the cut, dashed.
    var caida: CGPath? {
        guard rota, !nueva else { return nil }
        let p = CGMutablePath()
        p.move(to: .init(x: corteX + 9, y: caja.minY))
        baja(p, caja.maxX, caja.minY, caja.maxY)
        return p
    }

    /// The two strokes of the cut.
    var corte: CGPath? {
        guard rota, !nueva else { return nil }
        let p = CGMutablePath(), t = caja.minY
        for x in [corteX - 7, corteX + 1] {
            p.move(to: .init(x: x, y: t + 6))
            p.addLine(to: .init(x: x + 7, y: t - 6))
        }
        return p
    }

    /// The doors behind the first, one step lower and further each.
    var detras: CGPath? {
        guard puertas > 1, !rota, !nueva else { return nil }
        let p = CGMutablePath(), t = caja.minY, x0 = caja.minX + Self.puerta.maxX
        for i in 0..<(min(puertas, Self.maxPuertas) - 1) {
            let y = t - Self.puerta.height + 7 * CGFloat(i + 1), x = x0 + 9 * CGFloat(i + 1)
            p.move(to: .init(x: x - 9 + 1.2, y: y))
            p.addLine(to: .init(x: x - 6, y: y))
            p.addQuadCurve(to: .init(x: x, y: y + 6), control: .init(x: x, y: y))
            p.addLine(to: .init(x: x, y: t))
        }
        return p
    }

    var pomo: CGPoint? {
        guard puertas > 0, !rota, !nueva else { return nil }
        return .init(x: caja.minX + Self.puerta.maxX - 12, y: caja.minY - Self.puerta.height / 2 + 4)
    }

    private func baja(_ p: CGMutablePath, _ b: CGFloat, _ t: CGFloat, _ f: CGFloat) {
        p.addLine(to: .init(x: b - Self.esquina, y: t))
        p.addQuadCurve(to: .init(x: b, y: t + Self.esquina), control: .init(x: b, y: t))
        p.addLine(to: .init(x: b, y: f - Self.suelo))
        p.addQuadCurve(to: .init(x: b + Self.suelo, y: f), control: .init(x: b, y: f))
        p.addLine(to: .init(x: ancho, y: f))
    }

    private func abrePuerta(_ p: CGMutablePath) {
        let t = caja.minY, d = caja.minX + Self.puerta.minX, w = Self.puerta.width, h = Self.puerta.height
        p.addLine(to: .init(x: d - 7, y: t))
        p.addQuadCurve(to: .init(x: d, y: t - 7), control: .init(x: d, y: t))
        p.addLine(to: .init(x: d, y: t - h + 9))
        p.addQuadCurve(to: .init(x: d + 9, y: t - h), control: .init(x: d, y: t - h))
        p.addLine(to: .init(x: d + w - 9, y: t - h))
        p.addQuadCurve(to: .init(x: d + w, y: t - h + 9), control: .init(x: d + w, y: t - h))
        p.addLine(to: .init(x: d + w, y: t - 7))
        p.addQuadCurve(to: .init(x: d + w + 7, y: t), control: .init(x: d + w, y: t))
    }

    /// From the left wall, the loop of the F, down to the box's top edge.
    private func entrada(_ p: CGMutablePath) {
        let x = caja.maxX - 120, z = caja.minY - 176, t = caja.minY
        func q(_ u: CGFloat, _ v: CGFloat) -> CGPoint { .init(x: x + (u - 118) * 0.95, y: z + (v - 90) * 0.95) }
        p.move(to: .init(x: 0, y: z + 7))
        p.addLine(to: .init(x: max(8, x - 210), y: z + 7))
        p.addCurve(to: q(105, 121.8), control1: .init(x: x - 120, y: z + 7), control2: q(70, 115))
        p.addCurve(to: q(191.9, 115.3), control1: q(139.8, 128.4), control2: q(174.6, 129.2))
        p.addCurve(to: q(178.9, 91), control1: q(200.6, 106.6), control2: q(196.3, 92.7))
        p.addCurve(to: q(124.6, 128.4), control1: q(152.8, 88.4), control2: q(131.1, 106.6))
        p.addCurve(to: .init(x: x, y: t - 60), control1: q(119, 148), control2: q(118.1, 160))
        p.addLine(to: .init(x: x, y: t - Self.esquina))
        p.addQuadCurve(to: .init(x: x - Self.esquina, y: t), control: .init(x: x, y: t))
    }

    /// All around the box, back to where it came in.
    private func vuelta(_ p: CGMutablePath) {
        let (a, b, t, f, r) = (caja.minX, caja.maxX, caja.minY, caja.maxY, Self.esquina)
        p.addLine(to: .init(x: a + r, y: t))
        p.addQuadCurve(to: .init(x: a, y: t + r), control: .init(x: a, y: t))
        p.addLine(to: .init(x: a, y: f - r))
        p.addQuadCurve(to: .init(x: a + r, y: f), control: .init(x: a, y: f))
        p.addLine(to: .init(x: b - r, y: f))
        p.addQuadCurve(to: .init(x: b, y: f - r), control: .init(x: b, y: f))
        p.addLine(to: .init(x: b, y: t + r))
        p.addQuadCurve(to: .init(x: b - r, y: t), control: .init(x: b, y: t))
        p.addLine(to: .init(x: b - 120 - r, y: t))
    }
}

/// The line drawn: Core Animation layers that cost nothing while they stand still. Flame only while
/// Fogar works, with a light that travels along it (never under Reduce Motion or out of sight).
struct LineaChat: NSViewRepresentable {
    let trazo: TrazoChat
    let trabaja: Bool
    /// The box has the keyboard: a heavier line.
    let foco: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.ventanaVisible) private var visible

    func makeNSView(context: Context) -> Vista { Vista() }

    func updateNSView(_ v: Vista, context: Context) {
        v.poner(trazo, trabaja: trabaja, foco: foco, luz: trabaja && !reduce && visible, quieta: reduce)
    }

    final class Vista: NSView {
        private let entera = CAShapeLayer(), caida = CAShapeLayer(), corte = CAShapeLayer()
        private let detras = CAShapeLayer(), pomo = CAShapeLayer(), luz = CAShapeLayer()
        private var trazo: TrazoChat?
        private var trabaja = false, foco = false, conLuz = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for c in [detras, entera, caida, corte, pomo, luz] {
                c.fillColor = nil
                c.lineCap = .round
                c.lineJoin = .round
                c.actions = ["path": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
                layer?.addSublayer(c)
            }
            caida.lineDashPattern = [4, 6]
            corte.lineWidth = 2
            detras.lineWidth = 1.6
            luz.isHidden = true
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        func poner(_ t: TrazoChat, trabaja: Bool, foco: Bool, luz conLuz: Bool, quieta: Bool) {
            let color = trabaja != self.trabaja || trazo == nil
            let entra = t.nueva && trazo?.nueva != true && !quieta
            if t != trazo {
                trazo = t
                entera.path = t.entera
                caida.path = t.caida
                corte.path = t.corte
                detras.path = t.detras
                luz.path = t.entera
                pomo.path = t.pomo.map { CGPath(ellipseIn: CGRect(x: $0.x - 5.5, y: $0.y - 5.5, width: 11, height: 11), transform: nil) }
            }
            if foco != self.foco || entera.lineWidth == 1 {
                self.foco = foco
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for c in [entera, caida, luz] { c.lineWidth = foco ? 2.4 : 1.6 }
                CATransaction.commit()
            }
            if color {
                self.trabaja = trabaja
                pintar(animado: true)
            }
            if entra {
                let a = CABasicAnimation(keyPath: "strokeEnd")
                a.fromValue = 0
                a.duration = 0.8
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                entera.add(a, forKey: "entra")
            }
            if conLuz != self.conLuz {
                self.conLuz = conLuz
                encender()
            }
        }

        private func pintar(animado: Bool) {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setAnimationDuration(animado ? 0.4 : 0)
                let c = NSColor(trabaja ? Color.llama : .hueso).cgColor
                entera.strokeColor = c
                detras.strokeColor = c
                pomo.fillColor = c
                caida.strokeColor = NSColor(Color.huesoTenue).cgColor
                corte.strokeColor = NSColor(Color.error).cgColor
                luz.strokeColor = NSColor(Color.chispa).cgColor
                CATransaction.commit()
            }
        }

        /// 6 % of the line, end to end in a bit over 2 s, then it rests: 4 s in all.
        private func encender() {
            luz.isHidden = !conLuz
            luz.removeAllAnimations()
            guard conLuz, window != nil else { return }
            func corre(_ clave: String, _ de: Double, _ a: Double) -> CAKeyframeAnimation {
                let k = CAKeyframeAnimation(keyPath: clave)
                k.values = [de, a, a]
                k.keyTimes = [0, 0.55, 1]
                return k
            }
            let g = CAAnimationGroup()
            g.animations = [corre("strokeStart", 0, 1), corre("strokeEnd", 0.06, 1)]
            g.duration = 4
            g.beginTime = CACurrentMediaTime() + 0.7
            g.repeatCount = .infinity
            luz.strokeStart = 0
            luz.strokeEnd = 0
            luz.add(g, forKey: "luz")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            encender() // a layer out of a window loses its animations
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            pintar(animado: false)
        }
    }
}
