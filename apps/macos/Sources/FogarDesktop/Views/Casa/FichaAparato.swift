import SwiftUI

/// A device: its drawing on the line, its name and state, and what the house lets one do with it.
struct FichaAparato: View {
    enum Forma: Equatable {
        /// One of a row; `alto`, its tallest drawing, so all stand on the same floor.
        case enFila(alto: CGFloat)
        /// Alone in its row: the drawing on the left, words and buttons on the right.
        case sola
        case ampliada
    }

    let a: Aparato
    let forma: Forma
    @Environment(Casa.self) private var casa
    @Environment(\.colorScheme) private var esquema

    private var z: CGFloat {
        switch forma {
        case .enFila: 0.88
        case .sola: 122 / DibujoAparato.alto(a.dibujo)
        case .ampliada: 1.05
        }
    }
    private var suelo: CGFloat {
        switch forma {
        case .enFila(let h): h * z + 10 - 12 * z
        case .sola: 6 + (DibujoAparato.alto(a.dibujo) - 12) * z
        case .ampliada: DibujoAparato.alto(a.dibujo) * z + 22 - 12 * z
        }
    }

    /// Every action the drawing offers with the hand.
    private var tocable: Bool {
        !a.dibujo.soloLee && a.e.responde && a.controles?.contains { casa.puede(a, $0.action) } == true
    }

    var body: some View {
        let _ = cuerpo("FichaAparato")
        Group {
            if forma == .sola {
                ZStack(alignment: .topLeading) {
                    dibujo
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 0) { palabras }
                        Spacer(minLength: 0)
                        BotonesAparato(a: a)
                    }
                    .padding(.leading, 246).padding(.trailing, 48).frame(height: suelo)
                }
                .frame(height: 130)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    dibujo.frame(height: suelo + 3)
                    VStack(alignment: .leading, spacing: 0) {
                        palabras
                        Spacer(minLength: 8)
                        BotonesAparato(a: a, conTexto: forma == .ampliada)
                    }
                    .padding(.leading, 14).padding(.trailing, 6).padding(.top, 6).padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .overlay(alignment: .topTrailing) { if forma != .ampliada { BotonMas(a: a, tinta: a.dibujo.soloLee ? .huesoTenue : .huesoSuave).padding(6) } }
        .frame(maxHeight: forma == .ampliada ? nil : .infinity, alignment: .top)
        .clipped()
        .marcada(a.id, casa)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(a.real.nombre)
    }

    @ViewBuilder private var palabras: some View {
        let amp = forma == .ampliada
        Text(a.real.nombre).font(Tipo.texto(amp ? 19 : 15, peso: 650)).foregroundStyle(Color.hueso)
            .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(a.real.nombre)
        if a.e.responde, let v = a.consumo.map({ TextosCasa.valor(.contador, $0.e) }) ?? TextosCasa.valor(a.dibujo, a.e) {
            Text(v).font(Tipo.texto(24, peso: 350)).tracking(-0.7).monospacedDigit().foregroundStyle(Color.hueso).lineLimit(1).minimumScaleFactor(0.6)
        }
        EstadoFicha(a: a).font(Tipo.texto(amp ? 15 : 14)).lineLimit(3)
        if a.aviso == .duda || a.aviso.map({ if case .fallo = $0 { true } else { false } }) == true, a.puedeRepetir {
            Button("Probar otra vez") { casa.repetir(a) }.buttonStyle(AccionTexto()).padding(.top, 3)
        }
    }

    private var dibujo: some View {
        GeometryReader { g in
            let m = MarcoDibujo(centro: forma == .sola ? 120 : (g.size.width / 2).rounded(), suelo: suelo, z: z, cx: DibujoAparato.centro(a.dibujo))
            let d = DibujoAparato(dibujo: a.dibujo, e: a.e, tocable: tocable, claro: esquema == .light)
            ZStack(alignment: .topLeading) {
                // Past the floor: an open door's leaf and the glow go on behind the words.
                Canvas { ctx, t in d.pinta(ctx, tamano: t, marco: m, grueso: 2.1) }.frame(height: g.size.height + (forma == .sola ? 0 : 130)).allowsHitTesting(false).accessibilityHidden(true)
                if a.e.responde { MandosDibujo(a: a, m: m) }
            }
        }
    }
}

/// What is touched on the drawing itself.
private struct MandosDibujo: View {
    let a: Aparato
    let m: MarcoDibujo
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("MandosDibujo")
        let e = a.e
        switch a.dibujo {
        case .clima:
            let r = e.rangoTemperatura, paso = e.pasoTemperatura
            let fija = e.encendida && e.atr.temperatura != nil && casa.puede(a, "set_temperature")
            cifras(e).position(m.punto(80, 94)).allowsHitTesting(false)
            if fija, let t = e.atr.temperatura {
                Mando(a: a, nombre: "Temperatura de \(a.real.nombre)", texto: TextosCasa.grados(t), valor: t, rango: r, paso: paso, de: { p, s in
                    let x = p.x - s.width / 2, y = p.y - s.height / 2
                    guard hypot(x, y) > s.width * 0.29 else { return nil }
                    var g = (atan2(y, x) * 180 / .pi - 135 + 720).truncatingRemainder(dividingBy: 360)
                    if g > 315 { g = 0 }
                    let v = r.lowerBound + min(270, g) / 270 * (r.upperBound - r.lowerBound)
                    return ((v - r.lowerBound) / paso).rounded() * paso + r.lowerBound
                }, orden: { .temperatura($0, a.real) })
                .frame(width: 140 * m.z, height: 140 * m.z).position(m.punto(80, 92))
                BotonCasa(titulo: "Bajar \(TextosCasa.n(paso)) °C", icono: "minus", lado: 27) { casa.mandar(a, .temperatura(t - paso, a.real)) }.position(m.punto(23, 171))
                BotonCasa(titulo: "Subir \(TextosCasa.n(paso)) °C", icono: "plus", lado: 27) { casa.mandar(a, .temperatura(t + paso, a.real)) }.position(m.punto(137, 171))
            }

        case .persiana:
            if casa.puede(a, "set_cover_position"), let p = e.atr.posicion {
                Mando(a: a, nombre: "Apertura de \(a.real.nombre)", texto: TextosCasa.estado(.persiana, e), valor: p, rango: 0...100, paso: 5,
                      de: { p, s in ((1 - (p.y - 12 * m.z) / (s.height - 24 * m.z)) * 100).rounded().acotado(0, 100) }, orden: { .posicion($0) })
                    .frame(width: 90 * m.z, height: 184 * m.z).position(m.punto(65, 112))
            }

        case .tele:
            if e.encendida {
                HStack(spacing: 6) { Transporte(a: a, lado: 27) }.position(m.punto(110, 79))
                if let v = e.atr.volumen, casa.puede(a, "volume_set") {
                    volumen(v, de: { p, s in ((p.x - 12 * m.z) / (s.width - 24 * m.z) * 100).rounded().acotado(0, 100) })
                        .frame(width: 160 * m.z, height: 24 * m.z).position(m.punto(126, 129))
                }
                if casa.puede(a, "volume_mute") {
                    let mudo = e.atr.mudo == true
                    Button(mudo ? "Quitar el silencio" : "Silenciar", systemImage: mudo ? "speaker.slash" : "speaker.wave.2") { casa.mandar(a, .silencio(!mudo)) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.hueso)
                        .frame(width: 26, height: 24).contentShape(Rectangle()).help(mudo ? "Quitar el silencio" : "Silenciar").position(m.punto(31, 129))
                }
            }

        case .altavoz:
            if let v = e.atr.volumen, casa.puede(a, "volume_set") {
                volumen(v, de: { p, s in ((1 - (p.y - 12 * m.z) / (s.height - 24 * m.z)) * 100).rounded().acotado(0, 100) })
                    .frame(width: 60 * m.z, height: 100 * m.z).position(m.punto(60, 146))
            }

        case .ventilador:
            boton(e.encendida ? "Apagar" : "Encender", "turn_on", "turn_off", lado: 100).position(m.punto(60, 62))
            if let v = e.atr.porcentaje, casa.puede(a, "set_percentage") {
                Mando(a: a, nombre: "Velocidad de \(a.real.nombre)", texto: TextosCasa.estado(.ventilador, e), valor: e.encendida ? v : 0, rango: 0...100, paso: 5,
                      de: { p, s in ((1 - (p.y - 12 * m.z) / (s.height - 24 * m.z)) * 100).rounded().acotado(0, 100) }, orden: { .velocidad($0) })
                    .frame(width: 60 * m.z, height: 80 * m.z).position(m.punto(60, 152))
            }

        case .enchufe, .interruptor: boton(e.encendida ? "Apagar" : "Encender", "turn_on", "turn_off", lado: 80).position(m.punto(60, 133))

        case .robot:
            let limpia = e.estado == "cleaning", accion = limpia ? "pause" : "start"
            if casa.puede(a, accion) {
                gota(limpia ? "Pausar" : e.estado == "paused" ? "Seguir limpiando" : "Limpiar", lado: 96) { casa.mandar(a, Orden(accion: accion)) }
                    .position(m.punto(70, e.estado == "docked" ? 136 : 64))
            }

        case .alarma:
            ForEach(Self.modos, id: \.accion) { x in
                if casa.puede(a, x.accion) || e.estado == x.estado {
                    let g = x.grados * .pi / 180
                    BotonCasa(titulo: x.titulo, icono: x.icono, activo: e.estado == x.estado, lado: 27) { if e.estado != x.estado { casa.mandar(a, Orden(accion: x.accion)) } }
                        .position(m.punto(80 + 66 * sin(g), 117 - 66 * cos(g)))
                }
            }

        default: EmptyView()
        }
    }

    static let modos: [(accion: String, estado: String, titulo: String, icono: String, grados: Double)] = [
        ("alarm_disarm", "disarmed", "Desarmar", "lock.open", -100), ("alarm_arm_home", "armed_home", "Armar en casa", "house", -38),
        ("alarm_arm_night", "armed_night", "Armar de noche", "moon", 38), ("alarm_arm_away", "armed_away", "Armar fuera", "figure.walk", 100),
    ]

    private func cifras(_ e: Entidad) -> some View {
        let pide = e.encendida ? e.atr.temperatura : nil, ahora = e.atr.temperaturaAhora
        return VStack(spacing: 0) {
            Text((pide ?? ahora).map { TextosCasa.n($0) + "°" } ?? "–").font(Tipo.texto(28 * m.z / 0.88, peso: 400)).tracking(-1).foregroundStyle(Color.hueso)
            Text(ahora == nil ? "sin lectura" : pide == nil ? "ahora" : "ahora \(TextosCasa.n(ahora ?? 0))°").font(Tipo.texto(13)).foregroundStyle(Color.huesoSuave)
        }
        .monospacedDigit().fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func volumen(_ v: Double, de: @escaping (CGPoint, CGSize) -> Double?) -> some View {
        Mando(a: a, nombre: "Volumen de \(a.real.nombre)", texto: TextosCasa.pct(v * 100), valor: v * 100, rango: 0...100, paso: 5, de: de, orden: { .volumen($0) })
    }

    @ViewBuilder private func boton(_ t: String, _ enciende: String, _ apaga: String, lado: CGFloat) -> some View {
        let accion = a.e.encendida ? apaga : enciende
        if casa.puede(a, accion) { gota(t, lado: lado) { casa.mandar(a, Orden(accion: accion)) } }
    }

    private func gota(_ t: String, lado: CGFloat, _ accion: @escaping () -> Void) -> some View {
        Button(action: accion) { Circle().fill(.clear).contentShape(Circle()).frame(width: lado * m.z, height: lado * m.z) }
            .buttonStyle(.plain).help(t).accessibilityLabel("\(t) \(a.real.nombre)")
    }
}

/// Previous, play or pause, next: the ones it takes.
private struct Transporte: View {
    let a: Aparato
    var lado: CGFloat = 30
    var corto = false
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("Transporte")
        let suena = a.e.estado == "playing", accion = suena ? "media_pause" : "media_play"
        if !corto, casa.puede(a, "media_previous_track") { BotonCasa(titulo: "Anterior", icono: "backward.end.fill", lado: lado) { casa.mandar(a, Orden(accion: "media_previous_track")) } }
        if casa.puede(a, accion) { BotonCasa(titulo: suena ? "Pausar" : "Reproducir", icono: suena ? "pause.fill" : "play.fill", lado: lado) { casa.mandar(a, Orden(accion: accion)) } }
        if casa.puede(a, "media_next_track") { BotonCasa(titulo: "Siguiente", icono: "forward.end.fill", lado: lado) { casa.mandar(a, Orden(accion: "media_next_track")) } }
    }
}

/// The buttons under the words. Only what may be done: nothing dead.
struct BotonesAparato: View {
    let a: Aparato
    /// In the detail each says its name.
    var conTexto = false
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("BotonesAparato")
        if a.pregunta != nil { SiONo(a: a) } else if a.e.responde { HStack(spacing: 6) { botones } }
    }

    @ViewBuilder private var botones: some View {
        let e = a.e
        switch a.dibujo {
        case .clima where !conTexto:
            ForEach(Self.modos(e).prefix(3), id: \.self) { m in
                if casa.puede(a, "set_hvac_mode") {
                    BotonCasa(titulo: TextosCasa.modoClima(m), icono: Self.icono(m), activo: e.estado == m) { if e.estado != m { casa.mandar(a, .modoClima(m)) } }
                }
            }
        case .persiana:
            uno("Abrir", "chevron.up", "open_cover", si: e.atr.posicion.map { $0 < 100 } ?? true)
            if e.estado == "opening" || e.estado == "closing" { uno("Parar", "stop.fill", "stop_cover") }
            uno("Cerrar", "chevron.down", "close_cover", si: e.atr.posicion.map { $0 > 0 } ?? true)
        case .tele, .altavoz:
            let accion = e.encendida ? "turn_off" : "turn_on"
            if casa.puede(a, accion) { redondo(e.encendida ? "Apagar" : "Encender", "power", activo: e.encendida) { casa.mandar(a, Orden(accion: accion)) } }
            if a.dibujo == .altavoz, e.encendida { Transporte(a: a, corto: true) }
        case .robot:
            if e.estado == "cleaning" { uno("Pausar", "pause.fill", "pause") } else { uno(e.estado == "paused" ? "Seguir" : "Limpiar", "play.fill", "start") }
            if ["cleaning", "paused", "returning"].contains(e.estado ?? "") { uno("Parar", "stop.fill", "stop") }
            if e.estado != "docked", e.estado != "returning" { uno("A la base", "house", "return_to_base") }
        case .cerradura:
            if e.estado == "locked" { pildora("Abrir…", "unlock") } else { pildora("Cerrar", "lock") }
        case .caja(.valvula):
            if e.estado == "closed" { pildora("Abrir…", "open_valve") } else { pildora("Cerrar", "close_valve") }
        case .caja(.sirena):
            if e.encendida { pildora("Callar", "turn_off") } else { pildora("Hacer sonar…", "turn_on") }
        case .caja(.boton): pildora("Pulsar", "press")
        case .caja(.guion): pildora("Poner en marcha", "turn_on")
        default: EmptyView()
        }
    }

    static func modos(_ e: Entidad) -> [String] {
        let orden = ["heat", "cool", "heat_cool", "auto", "dry", "fan_only", "off"], hay = orden.filter(e.atr.modosClima.contains)
        // «Off» always has its place among the three of a card.
        return hay.contains("off") && hay.count > 3 ? Array(hay.prefix(2)) + ["off"] + hay.dropFirst(2).filter { $0 != "off" } : hay
    }
    private static func icono(_ m: String) -> String {
        ["heat": "sun.max", "cool": "snowflake", "off": "power", "dry": "drop", "fan_only": "wind", "auto": "clock"][m] ?? "thermometer.medium"
    }

    @ViewBuilder private func uno(_ t: String, _ icono: String, _ accion: String, si: Bool = true) -> some View {
        if si, casa.puede(a, accion) { redondo(t, icono) { casa.mandar(a, Orden(accion: accion)) } }
    }
    @ViewBuilder private func redondo(_ t: String, _ icono: String, activo: Bool? = nil, _ accion: @escaping () -> Void) -> some View {
        if conTexto {
            Button(action: accion) { Label(t, systemImage: icono).labelStyle(.titleAndIcon) }.buttonStyle(PildoraCasa(activo: activo == true))
        } else { BotonCasa(titulo: t, icono: icono, activo: activo, accion: accion) }
    }
    @ViewBuilder private func pildora(_ t: String, _ accion: String) -> some View {
        // The dots say that it asks first: only if it does.
        if casa.puede(a, accion) {
            Button(a.control(accion)?.decision == .confirm ? t : t.replacingOccurrences(of: "…", with: "")) { casa.mandar(a, Orden(accion: accion)) }.buttonStyle(PildoraCasa())
        }
    }
}

/// A row of devices: one line from edge to edge.
struct FilaAparatos: View {
    let ids: [String]
    let ancho: CGFloat
    @Environment(Casa.self) private var casa
    @Environment(\.displayScale) private var escala

    var body: some View {
        let _ = cuerpo("FilaAparatos")
        let l = ids.compactMap(casa.aparato)
        let bordes = Reparto.bordes(l.map { Reparto.peso($0.dibujo) }, ancho: ancho, escala: escala)
        let alto = l.map { DibujoAparato.alto($0.dibujo) }.max() ?? 0
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(l.enumerated()), id: \.element.id) { i, a in
                FichaAparato(a: a, forma: l.count == 1 ? .sola : .enFila(alto: alto))
                    .frame(width: bordes[i + 1] - bordes[i])
                    // Drawn over the card, not between two: the line is never cut.
                    .background(alignment: .leading) { if i > 0 { Rectangle().fill(Color.veta).frame(width: 1) } }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.vidrioFino))
        .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
        .overlay { RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta).allowsHitTesting(false) }
    }
}
