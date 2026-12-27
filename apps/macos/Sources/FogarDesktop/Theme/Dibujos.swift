import SwiftUI

/// Where a drawing goes in its card: the prototype's box (floor at y = 196) onto points.
struct MarcoDibujo {
    let centro: CGFloat
    let suelo: CGFloat
    let z: CGFloat
    let cx: CGFloat

    func punto(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: centro + (x - cx) * z, y: suelo + (y - 196) * z) }
    /// The other way: a pointer's place on the drawing.
    func dentro(_ p: CGPoint) -> CGPoint { CGPoint(x: cx + (p.x - centro) / z, y: 196 + (p.y - suelo) / z) }
}

/// The devices' drawings, each a single line that comes in by the left edge along the floor and goes
/// out by the right one: side by side they are one line (paths from the approved prototype, `dib.js`).
struct DibujoAparato {
    let dibujo: Dibujo
    let e: Entidad
    /// Something here can be touched: thick line and raised parts. If not, it is only read.
    let tocable: Bool
    let claro: Bool

    private static let F = "M-2600 196", R = "H2720"
    private static let omega = "\(F)H22C46 196 54 180 42 166A38 38 0 1 1 78 166C66 180 74 196 98 196\(R)"

    /// Its height in the prototype's box, and the middle of the drawing.
    static func alto(_ d: Dibujo) -> CGFloat {
        switch d {
        case .clima, .persiana, .tele, .robot, .altavoz, .cerradura, .ventilador, .alarma: 208
        case .camara, .lavadora, .nevera: 160
        default: 140
        }
    }
    static func centro(_ d: Dibujo) -> CGFloat {
        switch d {
        case .clima, .cerradura, .alarma: 80
        case .persiana: 65
        case .tele, .camara: 110
        case .robot: 70
        default: 60
        }
    }

    // MARK: Geometry shared with the controls

    static func angulo(_ t: Double, _ r: ClosedRange<Double>) -> Double {
        (135 + 270 * ((t - r.lowerBound) / (r.upperBound - r.lowerBound)).acotado(0, 1)) * .pi / 180
    }
    static func enDial(_ t: Double, _ r: ClosedRange<Double>, radio: Double) -> CGPoint {
        let a = angulo(t, r)
        return CGPoint(x: 80 + radio * cos(a), y: 92 + radio * sin(a))
    }
    /// The blind's lower edge for how open it is.
    static func yPersiana(_ p: Double) -> CGFloat { 32 + (100 - p) / 100 * 160 }

    var apagado: Bool {
        switch dibujo {
        case .clima, .tele, .altavoz, .ventilador, .enchufe, .interruptor, .camara, .caja(.sirena): !e.encendida
        case .persona: e.estado != "home" && e.estado != "on"
        default: false
        }
    }

    // MARK: Painting

    func pinta(_ base: GraphicsContext, tamano: CGSize, marco m: MarcoDibujo, grueso: CGFloat) {
        let nr = !e.responde
        let tinta: Color = nr || apagado ? .huesoTenue : .hueso
        let delgado = dibujo.soloLee || !tocable
        var ctx = base
        halo(ctx, m)
        ctx.translateBy(x: m.centro - m.cx * m.z, y: m.suelo - 196 * m.z)
        ctx.scaleBy(x: m.z, y: m.z)
        let g = grueso / m.z
        let p = Pincel(ctx: ctx, tinta: tinta, grueso: delgado ? g * 0.68 : g, fino: delgado ? g * 0.52 : g * 0.66, raya: nr ? [5, 6] : [],
                       claro: claro, relieve: tocable && !nr)
        cuerpo(p, nr: nr)
        // A thin drawing still stands on the same floor as the others.
        if delgado, let (a, b) = Self.pisa(dibujo) {
            Pincel(ctx: ctx, tinta: tinta, grueso: g, fino: g, raya: nr ? [5, 6] : [], claro: claro, relieve: false)
                .t("\(Self.F)H\(a)M\(b) 196\(Self.R)")
        }
    }

    /// Where the line leaves the floor and where it comes back.
    private static func pisa(_ d: Dibujo) -> (Double, Double)? {
        switch d {
        case .puerta: (24, 96)
        case .termometro: (26, 94)
        case .humedad, .contador, .pila, .enchufe, .interruptor, .caja: (22, 98)
        case .movimiento, .persona, .medida(.ruido): (20, 100)
        case .fuga: (18, 102)
        case .lavadora: (6, 114)
        case .nevera: (18, 102)
        case .camara: (66, 154)
        case .medida(.co2): (30, 92)
        case .medida(.claridad): (28, 92)
        case .clima: (28, 132)
        case .persiana: (8, 122)
        case .tele: (66, 154)
        case .robot: (34, 106)
        case .altavoz: (14, 106)
        case .cerradura: (78, 122)
        case .ventilador: (26, 94)
        case .alarma: (40, 120)
        case .medida(.particulas), .luz: nil
        }
    }

    private func halo(_ ctx: GraphicsContext, _ m: MarcoDibujo) {
        guard let color = colorHalo else { return }
        let c = m.punto(m.cx, dibujo == .clima ? 96 : 92), r = 200 * m.z
        ctx.drawLayer { l in
            l.translateBy(x: c.x, y: c.y)
            l.scaleBy(x: 1.2, y: 0.9)
            l.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)),
                   with: .radialGradient(Gradient(stops: [.init(color: color.opacity(0.28), location: 0), .init(color: color.opacity(0.13), location: 0.35),
                                                          .init(color: color.opacity(0), location: 1)]), center: .zero, startRadius: 0, endRadius: r))
        }
    }

    private var colorHalo: Color? {
        guard e.responde else { return nil }
        if dibujo == .tele { return e.encendida ? Color(hex: claro ? 0x7FA3B0 : 0xBFD3DA).opacity(0.8) : nil }
        guard dibujo == .clima else { return nil }
        switch TextosCasa.trabaja(e) {
        case .calienta: return Self.calor(claro)
        case .enfria: return Self.frio(claro)
        default: return nil
        }
    }
    static func calor(_ claro: Bool) -> Color { Color(hex: claro ? 0xC4661A : 0xFFAE6B) }
    static func frio(_ claro: Bool) -> Color { Color(hex: claro ? 0x2A78B8 : 0x8CCBFF) }

    private func cuerpo(_ p: Pincel, nr: Bool) {
        let F = Self.F, R = Self.R
        let on = e.encendida && !nr
        let hueco = Color.piedra
        switch dibujo {
        case .clima:
            p.t("\(F)H28C64 196 66 163 37.6 134.4A60 60 0 1 1 122.4 134.4C94 163 96 196 132 196\(R)")
            guard !nr else { return }
            let r = e.rangoTemperatura
            for t in stride(from: r.lowerBound.rounded(.up), through: r.upperBound, by: 1) {
                p.f(linea(Self.enDial(t, r, radio: 51), Self.enDial(t, r, radio: Int(t) % 5 == 0 ? 45 : 48)))
            }
            let ahora = e.atr.temperaturaAhora, pide = e.atr.temperatura
            if let ahora, let pide, let c = colorHalo {
                var arco = Path()
                arco.addArc(center: CGPoint(x: 80, y: 92), radius: 60, startAngle: .radians(Self.angulo(min(ahora, pide), r)),
                            endAngle: .radians(Self.angulo(max(ahora, pide), r)), clockwise: false)
                p.ctx.stroke(arco, with: .color(c), style: StrokeStyle(lineWidth: 7, lineCap: .round))
            }
            if let ahora { p.t(linea(Self.enDial(ahora, r, radio: 54), Self.enDial(ahora, r, radio: 67))) }
            if on, let pide { p.pomo(circulo(Self.enDial(pide, r, radio: 60), 9)) }

        case .persiana:
            let abierta = e.atr.posicion ?? (e.estado == "closed" ? 0 : 100), y = Self.yPersiana(abierta)
            p.ctx.fill(Trazo.path("M20 14H110V196H20Z"), with: .color(Color(hex: 0xA0BEC8, alpha: claro ? 0.3 : 0.12)))
            p.f("M65 30V196", 0.7)
            if !nr {
                var tela = p
                tela.ctx.clip(to: Path(CGRect(x: 20, y: 30, width: 90, height: max(0, y - 30))))
                tela.ctx.fill(Path(CGRect(x: 21, y: 30, width: 88, height: 166)), with: .color(Color(hex: claro ? 0xCFC8BA : 0x26312F)))
                for i in 0..<20 { tela.f(linea(CGPoint(x: 22, y: y - CGFloat(i) * 9), CGPoint(x: 108, y: y - CGFloat(i) * 9))) }
            }
            p.f("M20 30H110")
            p.t("\(F)H8C17 196 20 193 20 184V22C20 17 23 14 28 14H102C107 14 110 17 110 22V184C110 193 113 196 122 196\(R)")
            if !nr {
                p.t(linea(CGPoint(x: 21, y: y), CGPoint(x: 109, y: y)))
                if tocable { p.pomo(Path(roundedRect: CGRect(x: 45, y: y - 5.5, width: 40, height: 11), cornerRadius: 5.5)) }
            }

        case .tele:
            if on { p.ctx.fill(Path(roundedRect: CGRect(x: 14, y: 36, width: 192, height: 114), cornerRadius: 8), with: .color(Color(hex: claro ? 0x7FA3B0 : 0xC9DADF, alpha: 0.13))) }
            p.t("\(F)H66C90 196 96 188 96 170V150H22C17 150 14 147 14 142V44C14 39 17 36 22 36H198C203 36 206 39 206 44V142C206 147 203 150 198 150H124V170C124 188 130 196 154 196\(R)")
            if on, let v = e.atr.volumen, tocable {
                let x = 58 + v.acotado(0, 1) * 136
                p.f("M58 129H194")
                p.ctx.stroke(linea(CGPoint(x: 58, y: 129), CGPoint(x: x, y: 129)), with: .color(p.tinta.opacity(e.atr.mudo == true ? 0.35 : 1)),
                             style: StrokeStyle(lineWidth: 5, lineCap: .round))
                p.pomo(circulo(CGPoint(x: x, y: 129), 8))
            }

        case .altavoz:
            let y = 184 - (e.atr.volumen ?? 0) * 76
            for i in 0..<9 {
                let fila = 108 + CGFloat(i) * 9.5
                p.ctx.stroke(linea(CGPoint(x: 37, y: fila), CGPoint(x: 83, y: fila)), with: .color(p.tinta.opacity(fila >= y && !nr ? 1 : 0.5)),
                             style: StrokeStyle(lineWidth: p.fino, lineCap: .round, dash: [1, 5]))
            }
            p.t("\(F)H14C27 196 30 192 30 182V84C30 70 42 64 60 64C78 64 90 70 90 84V182C90 192 93 196 106 196\(R)")
            p.f("M30 84C30 94 44 98 60 98C76 98 90 94 90 84")
            if !nr, tocable, e.atr.volumen != nil { p.pomo(Path(roundedRect: CGRect(x: 42, y: y - 5.5, width: 36, height: 11), cornerRadius: 5.5)) }

        case .robot:
            let base = e.estado == "docked" || nr
            if !base { p.t("M70 111C70 128 36 122 36 140C36 158 76 154 76 138C76 124 52 130 60 150C68 168 110 160 110 142C110 128 86 132 90 150C94 168 70 164 70 184") }
            p.t("\(F)H34C42 196 44 194 44 189C44 186 46 184 49 184H91C94 184 96 186 96 189C96 194 98 196 106 196\(R)")
            var b = p
            b.ctx.translateBy(x: 0, y: base ? 136 : 64)
            if !base { b.f("M42 -24L18 -34M42 -24L23.5 -42.5M42 -24L32 -48") }
            b.cuerpo(circulo(CGPoint(x: 70, y: 0), 46), encendido: false, trazo: true)
            b.f("M34.2 -15A39 39 0 0 1 105.8 -15")
            if !nr { b.cuerpo(circulo(CGPoint(x: 70, y: -10), 13), encendido: true) }
            b.f("M27 16H113M58 16V30H82V16")

        case .ventilador:
            p.t("\(F)H26C50 196 60 192 60 172V112")
            p.t("M60 172C60 192 70 196 94 196\(R)")
            p.t(circulo(CGPoint(x: 60, y: 62), 50))
            p.f(circulo(CGPoint(x: 60, y: 62), 44), 0.5)
            guard !nr else { return }
            for a in [0.0, 120, 240] {
                var h = p
                h.ctx.translateBy(x: 60, y: 62)
                h.ctx.rotate(by: .degrees(a))
                h.ctx.translateBy(x: -60, y: -62)
                h.ctx.fill(Trazo.path("M60 56C46 46 46 26 58 25C72 24 76 40 64 57"), with: .color(p.tinta.opacity(0.14)))
                h.t("M60 56C46 46 46 26 58 25C72 24 76 40 64 57")
            }
            p.cuerpo(circulo(CGPoint(x: 60, y: 62), 12), encendido: true)
            if tocable, e.atr.porcentaje != nil {
                p.pomo(Path(roundedRect: CGRect(x: 42, y: 174 - (on ? e.atr.porcentaje ?? 0 : 0) * 0.56, width: 36, height: 11), cornerRadius: 5.5))
            }

        case .cerradura:
            p.t("\(F)H78C89 196 92 192 92 184V32C92 26 89 24 84 24H20C15 24 12 27 12 32V196")
            p.t("M2720 196H122C111 196 108 192 108 184V24")
            p.f("M108 92H140V132H108")
            p.f("M28 40H76V72H28ZM28 152H76V182H28Z", 0.6)
            let caja = Path(roundedRect: CGRect(x: 30, y: 86, width: 50, height: 52), cornerRadius: 10)
            p.ctx.fill(caja, with: .color(hueco))
            p.t(caja)
            guard !nr else { return }
            let x: CGFloat = e.estado == "locked" || e.estado == "unlocking" ? 130 : 88
            p.pomo(Path(roundedRect: CGRect(x: 44, y: 102, width: x - 44, height: 20), cornerRadius: 5))
            if tocable {
                p.ctx.stroke(Trazo.leer("M\(x - 9) 108V116M\(x - 14) 108V116"), with: .color(Pincel.noche), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }

        case .alarma:
            p.t("\(F)H40C66 196 78 178 66 159A44 44 0 1 1 94 159C82 178 94 196 120 196\(R)")
            guard !nr else { return }
            var s = p
            s.ctx.translateBy(x: 80, y: 117)
            s.ctx.rotate(by: .degrees(["armed_home": -38, "armed_night": 38, "armed_away": 100][e.estado ?? ""] ?? -100))
            s.ctx.translateBy(x: -80, y: -117)
            s.cuerpo(circulo(CGPoint(x: 80, y: 117), 32), encendido: false, trazo: true)
            s.pomo(Trazo.path("M75 91Q80 82 85 91V128Q80 133 75 128Z"))

        case .enchufe, .interruptor:
            if !nr { p.cuerpo(circulo(CGPoint(x: 60, y: 133), 31), encendido: on) }
            p.t(Self.omega)
            p.f(circulo(CGPoint(x: 60, y: 133), 31))
            guard !nr else { return }
            let dentro: Color = on && tocable ? Pincel.noche : .huesoSuave
            if dibujo == .enchufe {
                for y in [122.0, 144] { p.ctx.fill(circulo(CGPoint(x: 60, y: y), 3.5), with: .color(dentro)) }
                p.ctx.stroke(Trazo.path("M34 129V137M86 129V137"), with: .color(dentro), style: StrokeStyle(lineWidth: 4, lineCap: .round))
            } else {
                p.ctx.stroke(on ? Trazo.path("M60 121V145") : circulo(CGPoint(x: 60, y: 133), 9), with: .color(dentro), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
            }

        case .puerta:
            let abierta = e.estado == "on"
            if abierta { p.ctx.fill(Trazo.path("M36 76H84V196H36Z"), with: .color(p.tinta.opacity(0.2))) }
            p.t("\(F)H24C33 196 36 193 36 185V82C36 78 38 76 42 76H78C82 76 84 78 84 82V185C84 193 87 196 96 196\(R)")
            guard !nr else { return }
            if abierta { p.ctx.fill(Trazo.path("M36 80L62 90V206L36 196Z"), with: .color(hueco)) }
            p.t(abierta ? "M36 80L62 90V206L36 196Z" : "M43 196V84H77V196")
            p.f(circulo(CGPoint(x: abierta ? 55 : 70, y: abierta ? 148 : 138), 2.5))

        case .termometro:
            if let v = e.numero, !nr {
                // °F keeps its own scale: only the height of the column changes.
                let c = e.atr.unidad == "°F" ? (v - 32) / 1.8 : v
                let calor = Self.calor(claro)
                p.ctx.stroke(linea(CGPoint(x: 60, y: 168), CGPoint(x: 60, y: 150 - ((c + 10) / 50).acotado(0, 1) * 64)), with: .color(calor),
                             style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                p.ctx.fill(circulo(CGPoint(x: 60, y: 170), 6), with: .color(calor))
            }
            p.t("\(F)H26C46 196 58 194 52 184A16 16 0 0 1 52 156V84A8 8 0 0 1 68 84V156A16 16 0 0 1 68 184C62 194 74 196 94 196\(R)")
            p.f("M76 92H82M76 108H80M76 124H82M76 140H80")

        case .humedad:
            if let v = e.numero, !nr {
                var agua = p.ctx
                agua.clip(to: Trazo.path("M48 184C28 164 44 128 60 92C76 128 92 164 72 184C68 190 52 190 48 184Z"))
                let y = 188 - v.acotado(0, 100) / 100 * 96
                agua.fill(Trazo.leer("M20 \(y)Q40 \(y - 5) 60 \(y)T100 \(y)V200H20Z"), with: .color(Self.agua(claro)))
            }
            p.t("\(F)H22C44 196 54 191 48 184C28 164 44 128 60 92C76 128 92 164 72 184C66 191 76 196 98 196\(R)")

        case .contador:
            p.t(Self.omega)
            p.f("M42 118H78V130H42ZM54 118V130M66 118V130")
            p.t("M34 146C50 151 70 151 86 146")
            p.f("M54 149H66")

        case .medida(let q):
            switch q {
            case .co2:
                p.t("\(F)H30C44 196 46 186 38 178C26 172 24 152 40 148C40 130 62 124 70 138C86 132 98 148 90 162C96 174 84 182 78 180C72 188 78 196 92 196\(R)")
                p.f("M54 150A9 9 0 1 0 54 164M66 148A9 9 0 1 1 65.9 148")
            case .particulas:
                p.t("\(F)\(R)")
                for (x, y, r) in [(38, 112, 3), (60, 98, 4.5), (82, 118, 2.5), (48, 140, 4), (74, 146, 5), (34, 166, 2.5), (60, 172, 3), (88, 170, 3.5)] as [(Double, Double, Double)] {
                    p.ctx.fill(circulo(CGPoint(x: x, y: y), r), with: .color(p.tinta))
                }
            case .ruido: p.t("\(F)H20C28 196 28 176 34 176C41 176 40 196 46 196C54 196 51 112 60 112C69 112 66 196 74 196C80 196 79 164 86 164C92 164 92 196 100 196\(R)")
            case .claridad:
                p.t("\(F)H28A32 32 0 0 1 92 196\(R)")
                p.f("M60 152V136M29 165L18 154M91 165L102 154M41 156L34 142M79 156L86 142")
            }

        case .movimiento:
            p.t("\(F)H20C36 196 40 190 40 176V160C40 148 48 140 60 140C72 140 80 148 80 160V176C80 190 84 196 100 196\(R)")
            p.f("M40 164H80M52 142V164M68 142V164")
            if on { p.t("M46 126C54 119 66 119 74 126M37 114C50 102 70 102 83 114M28 102C46 85 74 85 92 102") }

        case .persona:
            p.t("\(F)H20C32 196 30 166 50 157A22 22 0 1 1 70 157C90 166 88 196 100 196\(R)")

        case .pila:
            if let v = e.numero, !nr {
                let h = max(3, v.acotado(0, 100) / 100 * 92)
                p.ctx.fill(Path(roundedRect: CGRect(x: 45, y: 191 - h, width: 30, height: h), cornerRadius: 3), with: .color(p.tinta.opacity(0.42)))
            }
            p.t("\(F)H22C36 196 40 193 40 184V102C40 97 43 94 48 94H52V88H68V94H72C77 94 80 97 80 102V184C80 193 84 196 98 196\(R)")

        case .fuga:
            p.t("\(F)H18C30 196 34 192 34 186C34 180 38 178 44 178H76C82 178 86 180 86 186C86 192 90 196 102 196\(R)")
            if on { p.ctx.fill(Trazo.path("M60 100C52 118 46 126 46 137A14 14 0 0 0 74 137C74 126 68 118 60 100Z"), with: .color(Self.agua(claro))) }
            p.t("M60 100C52 118 46 126 46 137A14 14 0 0 0 74 137C74 126 68 118 60 100Z")
            if !on { p.f("M40 104L82 158") }

        case .lavadora:
            p.t("\(F)H6C13 196 16 193 16 186V66C16 61 19 58 24 58H96C101 58 104 61 104 66V186C104 193 107 196 114 196\(R)")
            p.f("M16 82H104M26 70H52")
            p.f(circulo(CGPoint(x: 90, y: 70), 5))
            p.t(circulo(CGPoint(x: 60, y: 138), 38))
            p.f(circulo(CGPoint(x: 60, y: 138), 29))
            if e.conDato, !["off", "idle"].contains(e.estado ?? "") {
                p.ctx.fill(Trazo.path("M32 146Q46 139 60 146T88 146A29 29 0 0 1 32 146Z"), with: .color(Self.agua(claro).opacity(0.8)))
                p.f("M60 116C66 123 54 128 60 135M41 149C44 141 52 150 57 143M79 149C70 153 71 141 63 143")
            }

        case .nevera:
            p.t("\(F)H18C27 196 30 193 30 186V62C30 57 33 54 38 54H82C87 54 90 57 90 62V186C90 193 93 196 102 196\(R)")
            p.f("M30 104H90M40 76V92M40 116V144")

        case .camara:
            p.ctx.fill(Trazo.path("M26 58H194V166H26Z"), with: .color(hueco))
            p.t("\(F)H66C90 196 100 190 100 176V166H34C29 166 26 163 26 158V66C26 61 29 58 34 58H186C191 58 194 61 194 66V158C194 163 191 166 186 166H120V176C120 190 130 196 154 196\(R)")
            p.t(circulo(CGPoint(x: 110, y: 112), 25))
            if on {
                p.f("M40 82V72H50M170 72H180V82M40 142V152H50M170 152H180V142")
                p.f(circulo(CGPoint(x: 110, y: 112), 15))
                p.f(circulo(CGPoint(x: 110, y: 112), 4))
            } else {
                p.t("M90 97C100 108 120 108 130 97M95 119H125")
            }

        case .caja(let c):
            p.t("\(F)H22C31 196 34 193 34 186V120Q34 112 42 112H78Q86 112 86 120V186C86 193 89 196 98 196\(R)")
            p.f(circulo(CGPoint(x: 60, y: 146), 13))
            switch c {
            case .valvula: p.f("M47 146H73M60 133V124")
            case .sirena: p.f("M54 146A6 6 0 0 1 66 146V152H54ZM60 128V122")
            case .boton: p.f("M55 146H65M60 141V151")
            case .guion: p.f("M56 139L67 146L56 153Z")
            case .otro: p.f("M60 141V147M60 152V152.5")
            }

        case .luz: break // `DibujoLampara`
        }
    }

    private static func agua(_ claro: Bool) -> Color { Color(hex: claro ? 0x6DB3AE : 0x9CCFCB) }
}

private func circulo(_ c: CGPoint, _ r: CGFloat) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
private func linea(_ a: CGPoint, _ b: CGPoint) -> Path { Path { $0.move(to: a); $0.addLine(to: b) } }

/// The two strokes and the raised parts of every drawing.
struct Pincel {
    static let noche = Color(hex: 0x0B1012)

    var ctx: GraphicsContext
    let tinta: Color
    let grueso: CGFloat
    let fino: CGFloat
    let raya: [CGFloat]
    let claro: Bool
    /// Raised parts say «touch here»: without it only their outline is left.
    let relieve: Bool

    func t(_ d: String) { t(Trazo.path(d)) }
    func t(_ p: Path) { ctx.stroke(p, with: .color(tinta), style: StrokeStyle(lineWidth: grueso, lineCap: .round, lineJoin: .round, dash: raya)) }
    func f(_ d: String, _ alfa: Double = 1) { f(Trazo.path(d), alfa) }
    func f(_ p: Path, _ alfa: Double = 1) {
        ctx.stroke(p, with: .color(tinta.opacity(alfa)), style: StrokeStyle(lineWidth: fino, lineCap: .round, lineJoin: .round, dash: raya))
    }

    /// Part of the thing itself: bone when it is on, slate when it is off.
    func cuerpo(_ p: Path, encendido: Bool, trazo: Bool = false) {
        if relieve { Self.relieve(ctx, p, encendido: encendido, claro: claro) }
        if trazo || !relieve { t(p) }
    }

    /// What the hand takes.
    func pomo(_ p: Path) {
        guard relieve else { return }
        Self.relieve(ctx, p, encendido: true, claro: claro)
        ctx.stroke(p, with: .color(Self.noche), lineWidth: 2)
    }

    static func relieve(_ ctx: GraphicsContext, _ p: Path, encendido: Bool, claro: Bool) {
        let c: [Color] = encendido ? [Color(hex: 0xFFFDF8), Color(hex: 0xCBC2B4)] : claro ? [Color(hex: 0xC9C2B4), Color(hex: 0xA9A293)] : [Color(hex: 0x53615F), Color(hex: 0x2C3736)]
        let b = p.boundingRect
        ctx.drawLayer { l in
            l.addFilter(.shadow(color: .black.opacity(claro ? 0.3 : 0.65), radius: 2, y: 2))
            l.fill(p, with: .linearGradient(Gradient(colors: c), startPoint: CGPoint(x: b.midX, y: b.minY), endPoint: CGPoint(x: b.midX, y: b.maxY)))
        }
    }
}

/// The lamps, in a box of 120 × 92: `cuelga` from the ceiling, or stands on the wire.
struct DibujoLampara {
    enum Pieza { case trazo(String), fino(String), pantalla(String), cuello(String), haz(String), led(CGRect) }
    let cuelga: Bool
    let piezas: [Pieza]
    var transforma = CGAffineTransform.identity

    static func de(_ l: Dibujo.Lampara) -> DibujoLampara {
        switch l {
        case .colgante: .init(cuelga: true, piezas: [.trazo("M60 -4V8C60 19 49 16 49 24C49 32 66 31 66 23C66 16 56 19 58 30C59 35 60 36 60 42"), .haz("M30 76H90L98 100H22Z"),
                                                     .pantalla("M60 42C45 42 30 54 27 76H93C90 54 75 42 60 42Z")])
        case .pie: .init(cuelga: false, piezas: [.trazo("M60 48V68C60 86 52 91 28 91M60 68C60 86 68 91 92 91"), .pantalla("M46 9C55 7 65 7 74 9L88 45C70 49 50 49 32 45Z")])
        case .mesa: .init(cuelga: false, piezas: [.cuello("M60 50V56C45 61 45 84 56 91H64C75 84 75 61 60 56"), .pantalla("M48 15C56 13 64 13 72 15L86 47C69 51 51 51 34 47Z")])
        case .tira: .init(cuelga: false, piezas: [.haz("M24 44H92L96 91H20Z"),
                                                  .fino("M29 34V12H37V34M37 34V5H46V34M50 33L56 12L63 14L57 34M80 34C71 30 73 20 78 17V11H84V17C89 20 91 30 82 34"),
                                                  .trazo("M18 34H94C100 34 102 37 102 42V74C102 86 106 91 118 91"), .led(CGRect(x: 24, y: 38, width: 68, height: 6))])
        case .foco: .init(cuelga: true, piezas: [.haz("M46 54H74L92 100H28Z"), .trazo("M30 6H90M60 6V16"),
                                                 .cuello("M52 16H68C72 16 74 18 74 22V54H46V22C46 18 48 16 52 16Z"), .pantalla("M46 46H74V54H46Z")])
        case .bombilla: .init(cuelga: true, piezas: [.trazo("M60 -4V2C60 12 50 10 50 16C50 22 65 22 65 15C65 9 57 12 59 21"),
                                                     .pantalla("M52 33C52 44 39 50 39 65C39 77 48 86 60 86C72 86 81 77 81 65C81 50 68 44 68 33Z"), .cuello("M52 21H68V34H52Z"),
                                                     .fino("M56 34V56C49 68 59 74 60 62C61 74 71 68 64 56V34")],
                              transforma: CGAffineTransform(translationX: 9, y: -0.6).scaledBy(x: 0.85, y: 0.85))
        case .plafon: .init(cuelga: true, piezas: [.haz("M30 42H90L106 100H14Z"), .pantalla("M26 14H94C92 34 78 44 60 44C42 44 28 34 26 14Z"), .cuello("M36 5H84V14H36Z"), .trazo("M22 5H98")])
        case .guirnalda: .init(cuelga: true, piezas: [.trazo("M-20 -4L-8 8C24 38 96 38 128 8L142 -6")] + [(14, 24), (44, 30), (76, 30), (106, 24)].flatMap { x, y -> [Pieza] in
            [.pantalla("M\(x - 4) \(y + 8)c-5 5-7 9-7 14A11 11 0 0 0 \(x + 11) \(y + 22)c0-5-2-9-7-14Z"), .cuello("M\(x - 4) \(y)h8v8h-8Z")]
        })
        }
    }

    /// `caja`: where the 120 × 92 box goes. The strokes keep their width at any size.
    func pinta(_ ctx: GraphicsContext, caja: CGRect, tinta: Color, pano: PanoLuz?, claro: Bool, tocable: Bool, nr: Bool) {
        let z = min(caja.width / 120, caja.height / 92)
        let en = transforma.concatenating(CGAffineTransform(scaleX: z, y: z))
            .concatenating(CGAffineTransform(translationX: caja.midX - 60 * z, y: cuelga ? caja.minY : caja.maxY - 92 * z))
        func traza(_ p: Path, _ w: CGFloat) {
            ctx.stroke(p, with: .color(tinta), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round, dash: nr ? [5, 5] : []))
        }
        let t: CGFloat = tocable || nr ? 2.1 : 1.4
        for pieza in piezas {
            switch pieza {
            case .trazo(let d): traza(Trazo.path(d).applying(en), t)
            case .fino(let d): traza(Trazo.path(d).applying(en), 1.4)
            case .pantalla(let d), .cuello(let d):
                let p = Trazo.path(d).applying(en)
                if let pano {
                    if case .pantalla = pieza { ctx.fill(p, with: .color(pano.luce.opacity(pano.pantalla))) }
                    else { ctx.fill(p, with: .color(Pincel.noche.opacity(pano.tintaOscura ? 0.82 : 0.3))) }
                } else if tocable, !nr {
                    Pincel.relieve(ctx, p, encendido: false, claro: claro)
                }
                traza(p, t)
            case .haz(let d):
                guard let pano else { continue }
                let p = Trazo.path(d).applying(en), b = p.boundingRect
                ctx.fill(p, with: .linearGradient(Gradient(colors: [pano.luce.opacity(0.9 * pano.pantalla), pano.luce.opacity(0)]),
                                                  startPoint: CGPoint(x: b.midX, y: b.minY), endPoint: CGPoint(x: b.midX, y: b.maxY)))
            case .led(let r):
                let p = Path(roundedRect: r, cornerRadius: 3).applying(en)
                if let pano { ctx.fill(p, with: .color(pano.luce)) }
                traza(p, 1.4)
            }
        }
    }
}
