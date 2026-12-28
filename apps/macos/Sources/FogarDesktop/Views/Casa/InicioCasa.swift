import SwiftUI

/// The house at a glance and at hand: how it is, its rooms on one line, its scenes, and each room.
struct InicioCasa: View {
    let verTodos: () -> Void
    @Environment(Casa.self) private var casa
    @Environment(AgentLink.self) private var link
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("InicioCasa")
        ScrollViewReader { proxy in
            Pagina(titulo: "Inicio", maximo: .infinity) {
                if habla || casa.sesionSinVoz, let p = casa.pasarela { BotonDecir(puerta: p, sesionVieja: !habla).id(casa.cuenta) }
            } contenido: {
                ConAncho { ancho in
                    let piezas = casa.estancias.filter { !$0.inicio.isEmpty }.flatMap { s in [.cabecera(sala: s.id)] + PiezaCasa.de(s.inicio, casa: casa, ancho: ancho) }
                    VStack(alignment: .leading, spacing: 14) {
                        FraseResumen { id in ir(id, piezas, proxy) }
                        AvisoCasa()
                        if casa.resumen.salas.count > 1 || casa.resumen.apagables > 0 {
                            LineaEstancias(aSala: { id in mueve { proxy.scrollTo("s:" + id, anchor: .top) } }, aAparato: { id in ir(id, piezas, proxy) })
                        }
                        Escenas(tope: 8, ancho: ancho)
                        ListaPiezas(piezas: piezas, ancho: ancho)
                            .opacity(casa.vieja ? 0.5 : 1).saturation(casa.vieja ? 0.35 : 1)
                        if piezas.isEmpty, !casa.estancias.isEmpty {
                            HStack(spacing: 8) {
                                Text("Aquí salen las luces, el clima y lo de cada día.").suave()
                                Button("Todos los aparatos", action: verTodos).buttonStyle(PildoraCasa())
                            }
                        }
                    }
                    .frame(width: ancho, alignment: .leading)
                }
            }
        }
        .avisoFlotante()
        // Whatever the role: one of the home's own may come with it too.
        .task(id: [casa.cuenta, link.state.status?.account?.role, "\(habla)"]) {
            if !habla, link.state.status?.account != nil { await casa.mirarSesion() }
        }
    }

    private var habla: Bool { link.puede("house.announce") }

    private func mueve(_ f: () -> Void) { if reduce { f() } else { withAnimation(.easeOut(duration: Medida.base), f) } }
    private func ir(_ id: String, _ piezas: [PiezaCasa], _ proxy: ScrollViewProxy) {
        guard let p = piezas.first(where: { $0.tiene(id) }) else { return }
        mueve { proxy.scrollTo(p.id, anchor: .center) }
        casa.mirar(id)
    }
}

private struct FraseResumen: View {
    let ir: (String) -> Void
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("FraseResumen")
        let r = casa.resumen
        HStack(spacing: 7) {
            if let t = TextosCasa.noResponden(r, nombre: { casa.aparato($0)?.real.nombre }), let primero = r.malos.first {
                Button { ir(primero) } label: {
                    HStack(spacing: 5) { EstadoIcono(tono: .bad); Text(t).fontWeight(.semibold).foregroundStyle(Color.error) }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Ir al primero")
                punto
            }
            Text(TextosCasa.luces(r.luces))
            if let (v, sala) = r.temperatura { punto; Text(TextosCasa.grados(v)).help("La temperatura de \(sala)").accessibilityLabel("\(TextosCasa.grados(v)) en \(sala)") }
        }
        .font(Tipo.texto(15)).foregroundStyle(Color.huesoSuave).monospacedDigit().lineLimit(1)
        .padding(.top, -14)
    }
    private var punto: some View { Text("·").foregroundStyle(Color.huesoTenue).accessibilityHidden(true) }
}

/// One stretch for each room: lit where there is light, broken where something does not answer, with
/// the door that is open standing on it.
private struct LineaEstancias: View {
    let aSala: (String) -> Void
    let aAparato: (String) -> Void
    @Environment(Casa.self) private var casa
    @Environment(\.colorScheme) private var esquema

    var body: some View {
        let _ = cuerpo("LineaEstancias")
        HStack(alignment: .bottom, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                tramos
                ScrollView(.horizontal, showsIndicators: false) { tramos }
            }
            if casa.manda, !casa.vieja, casa.resumen.apagables > 0 {
                Button("Apagar la casa") { casa.apagar(casa.estancias.flatMap(\.todos), todaLaCasa: true) }
                    .buttonStyle(PildoraCasa())
                    .help(casa.resumen.apagables == 1 ? "La luz encendida de toda la casa" : "Las \(casa.resumen.apagables) luces encendidas de toda la casa")
            }
        }
    }

    private var tramos: some View {
        HStack(spacing: 0) { ForEach(casa.resumen.salas) { s in tramo(s) } }
    }

    private func tramo(_ s: ResumenCasa.Sala) -> some View {
        let luz = s.luces > 0, viva = !casa.vieja, claro = esquema == .light
        return Button { aSala(s.id) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Canvas { ctx, t in
                    let y = t.height - 6
                    var l = Path()
                    l.move(to: CGPoint(x: 0, y: y))
                    l.addLine(to: CGPoint(x: t.width, y: y))
                    let mal = s.malos > 0 || !viva
                    let color: Color = !viva ? .huesoTenue : s.malos > 0 ? .error : luz ? Color(hex: claro ? 0xC98A1E : 0xFFDDA6) : .huesoTenue
                    ctx.stroke(l, with: .color(color), style: StrokeStyle(lineWidth: 2.4, dash: mal ? [5, 5] : []))
                }
                .frame(height: 26)
                .background(alignment: .bottom) {
                    if luz, viva, s.malos == 0 { Rectangle().fill(Color(hex: 0xFFCD82, alpha: 0.5)).frame(height: 6).padding(.bottom, 3).blur(radius: 6) }
                }
                HStack(spacing: 6) {
                    Text(s.nombre).font(Tipo.texto(13.5, peso: 600)).foregroundStyle(luz && viva ? Color.hueso : .huesoSuave).lineLimit(1)
                    if s.malos > 0 { Circle().fill(Color.error).frame(width: 6, height: 6) }
                }
                .padding(.trailing, 8).fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(s.nombre): \(TextosCasa.sala(s))")
        .accessibilityLabel("\(s.nombre): \(TextosCasa.sala(s))")
        .overlay(alignment: .topTrailing) {
            if let p = s.abiertos.first {
                Button { aAparato(p) } label: {
                    Trazo.path("M4 18.8V5L15 1.5V21.5L4 18.8").stroke(Color.hueso, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                        .background(Trazo.path("M4 18.8V5L15 1.5V21.5L4 18.8").fill(Color.salaBaja))
                        .frame(width: 20, height: 23).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.trailing, 22)
                .help("Ir a \(casa.aparato(p)?.real.nombre ?? ""), abierta").accessibilityLabel("Ir a \(casa.aparato(p)?.real.nombre ?? ""), abierta")
            }
        }
    }
}

/// The scenes Home Assistant already has, the ones this person may use.
struct Escenas: View {
    var tope = Int.max
    /// Already plain (`Dibujo.plano`).
    var q = ""
    let ancho: CGFloat
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("Escenas")
        let l = Self.lista(casa, q).prefix(tope)
        if !l.isEmpty {
            let n = min(l.count, ancho < 560 ? 3 : 4), filas = stride(from: 0, to: l.count, by: n).map { Array(l[$0..<min($0 + n, l.count)]) }
            VStack(spacing: 1) {
                ForEach(filas, id: \.first?.id) { f in
                    HStack(spacing: 1) { ForEach(f) { Celda(a: $0) } }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
        }
    }

    static func lista(_ casa: Casa, _ q: String) -> [Aparato] {
        casa.escenas.compactMap(casa.aparato).filter { casa.puede($0, "turn_on") && (q.isEmpty || Dibujo.plano($0.nombre).contains(q) || "escenas".hasPrefix(q)) }
    }

    private struct Celda: View {
        let a: Aparato
        @Environment(Casa.self) private var casa
        @State private var hover = false

        var body: some View {
            let _ = cuerpo("Celda")
            Button { casa.lanzar(a) } label: {
                HStack(spacing: 9) {
                    Image(systemName: Self.icono(a.real.nombre)).font(.system(size: 14, weight: .medium))
                    Text(a.real.nombre).font(Tipo.texto(14.5, peso: 600)).lineLimit(1).minimumScaleFactor(0.85)
                }
                .foregroundStyle(Color.hueso).padding(.horizontal, 10)
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(hover ? Color.veloPulsado : .veloAlto).contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { hover = $0 }.help(a.real.nombre)
        }

        static func icono(_ n: String) -> String {
            let n = Dibujo.plano(n)
            for (claves, i) in [(["noche", "dormir"], "moon"), (["dia", "manana", "despertar"], "sun.max"), (["cine", "peli", "tele"], "film"), (["cena", "comida", "comer"], "fork.knife"),
                                (["leer", "lectura", "estudi"], "book"), (["fuera", "salir", "viaje"], "figure.walk"), (["fiesta", "musica"], "music.note")] where claves.contains(where: n.contains) { return i }
            return "play.circle"
        }
    }
}

/// What a group of orders did, while `Casa.aviso` lasts, with the way back.
private struct AvisoFlotante: ViewModifier {
    @Environment(Casa.self) private var casa
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let a = casa.aviso {
                HStack(spacing: 14) {
                    (Text(a.texto).foregroundStyle(Color.hueso) + Text(a.fallo.map { " " + $0 } ?? "").foregroundStyle(Color.error).fontWeight(.semibold))
                        .font(Tipo.texto(14)).fixedSize(horizontal: false, vertical: true)
                    if let b = a.boton { Button(b) { casa.aviso = nil; a.accion?() }.buttonStyle(PildoraCasa()) }
                }
                .padding(.leading, 16).padding(.trailing, a.boton == nil ? 16 : 10).padding(.vertical, 9)
                .frame(minHeight: 46)
                .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedraAlta).shadow(color: .black.opacity(0.35), radius: 14, y: 8))
                .overlay { RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta) }
                .frame(maxWidth: 560)
                .padding(.bottom, 18).padding(.horizontal, 28)
                .transition(reduce ? .opacity : .opacity.combined(with: .offset(y: 8)))
                .task(id: a.id) { AccessibilityNotification.Announcement(a.texto + " " + (a.fallo ?? "")).post() }
            }
        }
        .animation(.easeOut(duration: Medida.base), value: casa.aviso)
    }
}
extension View { func avisoFlotante() -> some View { modifier(AvisoFlotante()) } }
