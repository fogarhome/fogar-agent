import SwiftUI

/// The house: what there is, how it is, and handling it. Live only while it is on screen.
struct CasaView: View {
    private enum Pantalla { case inicio, todos, actividad }
    private struct Sesion: Equatable { let cuenta: String?; let ver: Bool; let visible: Bool }

    @Environment(AgentLink.self) private var link
    @Environment(\.ventanaVisible) private var visible
    @State private var pantalla = Pantalla.inicio
    private let casa = Casa.comun

    var body: some View {
        let _ = cuerpo("CasaView")
        let cuenta = link.state.status?.account?.username
        MarcoSeccion(titulo: "Casa") {
            VStack(spacing: 2) {
                FilaLista(titulo: "Inicio", icono: "house", activa: pantalla == .inicio) { pantalla = .inicio }
                FilaLista(titulo: "Todos los aparatos", icono: "square.grid.2x2", activa: pantalla == .todos) { pantalla = .todos }
                if hayActividad { FilaLista(titulo: "Actividad de la casa", icono: "clock.arrow.circlepath", activa: pantalla == .actividad) { pantalla = .actividad } }
            }
            .padding(.horizontal, 10).padding(.top, 4)
        } contenido: {
            // Never one account's house under another's name, not even for a frame.
            if casa.hayFoto, casa.conexion != .prohibida, cuenta == nil || cuenta == casa.cuenta {
                switch pantalla {
                case .inicio: InicioCasa(verTodos: { pantalla = .todos })
                case .todos: TodosCasa()
                case .actividad: if let p = casa.pasarela { PaginaActividadCasa(p).id(cuenta) }
                }
            } else {
                Pagina(titulo: pantalla == .inicio ? "Inicio" : pantalla == .todos ? "Todos los aparatos" : "Actividad de la casa") { SinCasa(sinCuenta: cuenta == nil) }
            }
        }
        .environment(casa)
        .task(id: Sesion(cuenta: cuenta, ver: link.puede("house.view"), visible: visible)) {
            casa.enganchar(link)
            guard let cuenta else { return casa.sinAgente() }
            guard visible else { return }
            await casa.seguir(link.pasarela, cuenta: cuenta)
        }
        .onChange(of: ["house.control", "house.open", "settings"].map(link.puede), initial: true) { casa.enganchar(link) }
        .onChange(of: hayActividad) { _, si in if !si, pantalla == .actividad { pantalla = .inicio } }
    }

    private var hayActividad: Bool { link.puede("audit") }
}

/// Why there is no house to show, in words, and what to do about it.
private struct SinCasa: View {
    let sinCuenta: Bool
    @Environment(Casa.self) private var casa
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let _ = cuerpo("SinCasa")
        if casa.conexion == .prohibida {
            Text("Tu cuenta no puede ver la casa. Lo decide quien la administra.").suave()
        } else if sinCuenta || casa.conexion == .caida {
            VStack(alignment: .leading, spacing: 10) {
                Estado(tono: .bad, texto: "Sin conexión con Casa.")
                Button("Ver conexión") { nav.abrirAjustes(.conexion) }.buttonStyle(EnlaceBoton())
            }
        } else if let ha = casa.ha, ha != "ready", ha != "syncing" {
            VStack(alignment: .leading, spacing: 10) {
                Estado(tono: .bad, texto: "Sin Home Assistant.")
                Text(TextosCasa.sinCasa(ha)).suave().frame(maxWidth: 460, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 20) {
                Text("Cargando la casa…").suave()
                // The line that is about to be there, still: nothing blinks while one waits.
                Canvas { ctx, t in
                    var x: CGFloat = 0
                    let y = t.height - 14
                    ctx.translateBy(x: 0, y: y - 196 * 0.88)
                    ctx.scaleBy(x: 0.88, y: 0.88)
                    while x < t.width / 0.88 {
                        ctx.stroke(Trazo.path("M0 196H22C46 196 54 180 42 166A38 38 0 1 1 78 166C66 180 74 196 98 196H170").offsetBy(dx: x, dy: 0), with: .color(.huesoTenue.opacity(0.6)),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: [5, 6]))
                        x += 170
                    }
                }
                .frame(height: 130).accessibilityHidden(true)
            }
        }
    }
}

/// What the page says above the house when it is not fully there.
struct AvisoCasa: View {
    @Environment(Casa.self) private var casa
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let _ = cuerpo("AvisoCasa")
        if casa.conexion == .caida || casa.sinHA {
            HStack(spacing: 8) {
                Estado(tono: .bad, texto: casa.conexion == .caida ? "Sin conexión con Casa." : "Sin Home Assistant.")
                Text("Esto es lo último que se supo.").suave()
                if casa.conexion == .caida { Button("Ver conexión") { nav.abrirAjustes(.conexion) }.buttonStyle(EnlaceBoton()) }
            }
            if casa.conexion != .caida { Text(TextosCasa.sinCasa(casa.ha)).suave().fixedSize(horizontal: false, vertical: true) }
        } else if !casa.manda {
            Text("Puedes ver la casa, pero no manejarla. Lo decide quien la administra.").suave()
        } else if casa.estancias.isEmpty {
            Text("Tu casa todavía no tiene aparatos que enseñar.").suave()
        }
    }
}

/// How a page of cards measures its width and what each lazy piece of it is.
enum PiezaCasa: Identifiable, Equatable {
    case cabecera(sala: String)
    case luces([String], grande: Bool)
    case fila([String])
    /// Settings and diagnostics of the devices: one line each.
    case linea(String)
    case familia(Dibujo.Familia)

    var id: String {
        switch self {
        case .cabecera(let s): "s:" + s
        case .luces(let l, _): "l:" + (l.first ?? "")
        case .fila(let l): "f:" + (l.first ?? "")
        case .linea(let i): "i:" + i
        case .familia(let f): "t:\(f.rawValue)"
        }
    }
    func tiene(_ i: String) -> Bool {
        switch self {
        case .luces(let l, _), .fila(let l): l.contains(i)
        case .linea(let x): x == i
        default: false
        }
    }

    /// The cards of a room, or of a family. A wide page takes more to a row; a narrow one, fewer.
    /// `iguales`: every light the same size.
    static func de(_ ids: [String], casa: Casa, ancho: CGFloat, iguales: Bool = false) -> [PiezaCasa] {
        let l = ids.compactMap(casa.aparato), luces = l.filter(\.esLuz).map(\.id)
        // Its main lamp large, as the prototype's living room: only with company enough to fill beside it.
        let grande = !iguales && luces.count >= 4 && casa.aparato(luces[0]).map { $0.dibujo == .luz(.colgante) || $0.dibujo == .luz(.plafon) } == true
        // In panels of up to 20, all alike: a wall of lights is drawn whole, and only what is near the screen should be.
        let n = (luces.count + 19) / 20
        let paredes = (0..<n).map { i in PiezaCasa.luces(Array(luces[luces.count * i / n..<luces.count * (i + 1) / n]), grande: grande && i == 0) }
        return paredes + Reparto.aparatos(l.filter { !$0.esLuz }, tope: 6.25 * (ancho / 728).acotado(0.8, 1.35)) { Reparto.peso($0.dibujo) }.map { .fila($0.map(\.id)) }
    }
}

/// The scroll of cards both pages share.
struct ListaPiezas: View {
    let piezas: [PiezaCasa]
    let ancho: CGFloat

    var body: some View {
        let _ = cuerpo("ListaPiezas")
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(piezas) { p in
                switch p {
                case .cabecera(let s): CabeceraSala(sala: s).padding(.top, 14)
                case .luces(let l, let grande): ParedLuces(ids: l, grande: grande, ancho: ancho).zIndex(-1)
                case .fila(let l): FilaAparatos(ids: l, ancho: ancho)
                case .linea(let i): LineaAparato(id: i)
                case .familia(let f): Text(f.titulo).font(Tipo.texto(16, peso: 650)).foregroundStyle(Color.hueso).frame(height: 28).padding(.top, 14).accessibilityAddTraits(.isHeader)
                }
            }
        }
        .frame(width: ancho, alignment: .leading)
    }
}

/// The width there is for the cards, in whole points: the drawings are cut at their edge.
struct ConAncho<C: View>: View {
    @ViewBuilder let contenido: (CGFloat) -> C
    @State private var ancho: CGFloat = 0

    var body: some View {
        let _ = cuerpo("ConAncho")
        VStack(alignment: .leading, spacing: 0) { if ancho > 0 { contenido(ancho) } }
            // `minWidth: 0`: what is inside has the last width fixed, and would keep the window from narrowing.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background { GeometryReader { g in Color.clear.onChange(of: g.size.width.rounded(.down), initial: true) { ancho = $1 } } }
    }
}

/// A room's name, one wire for all its lamps, and turning them off.
private struct CabeceraSala: View {
    let sala: String
    @Environment(Casa.self) private var casa
    @State private var tanteo = Tanteo()
    /// The lamps it started with: one that drops out half way is let go of too.
    @State private var movidas: [Aparato] = []
    @FocusState private var foco: Bool

    var body: some View {
        let _ = cuerpo("CabeceraSala")
        if let s = casa.estancias.first(where: { $0.id == sala }) {
            let luces = casa.luces(s.todos)
            let regulables = luces.filter { $0.real.regulable && $0.control("turn_on")?.decision == .allow && casa.puede($0, "turn_on") }
            let apagables = luces.filter { $0.e.encendida && $0.control("turn_off")?.decision == .allow && casa.puede($0, "turn_off") }
            HStack(spacing: 14) {
                Text(s.nombre).font(Tipo.texto(16, peso: 650)).foregroundStyle(Color.hueso).lineLimit(1).accessibilityAddTraits(.isHeader)
                if regulables.count >= 2 { regla(regulables, s.nombre) } else { Spacer(minLength: 0) }
                if !apagables.isEmpty {
                    Button(apagables.count == 1 ? "Apagar una luz" : "Apagar las \(apagables.count) luces") { casa.apagar(s.todos) }.buttonStyle(PildoraCasa())
                }
            }
            .frame(height: 28)
        }
    }

    private func regla(_ l: [Aparato], _ nombre: String) -> some View {
        let on = l.filter(\.e.encendida)
        let media = on.isEmpty ? 0 : (on.reduce(0) { $0 + ($1.e.brilloPct ?? 0) } / Double(on.count)).rounded()
        return GeometryReader { g in
            let x = (tanteo.valor ?? media) / 100 * (g.size.width - 22)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.hueso.opacity(0.2)).frame(height: 2).offset(y: 13)
                Rectangle().fill(Color.huesoSuave).frame(width: max(0, x), height: 2).offset(y: 13)
                UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7).fill(Color.hueso).frame(width: 22, height: 11).offset(x: x, y: 13)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { d in pon(((d.location.x - 11) / (g.size.width - 22) * 100).rounded().acotado(1, 100), l) }
                .onEnded { _ in tanteo.suelta() })
        }
        .help("Todas las luces de \(nombre) al mismo brillo")
        .focusable(interactions: .activate)
        .focused($foco)
        .focusEffectDisabled()
        .overlay { if foco { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hueso, lineWidth: 2) } }
        .onKeyPress(keys: [.upArrow, .rightArrow]) { _ in poco(5, media, l) }
        .onKeyPress(keys: [.downArrow, .leftArrow]) { _ in poco(-5, media, l) }
        .accessibilityElement()
        .accessibilityLabel("Brillo de las luces de \(nombre)")
        .accessibilityValue(on.isEmpty ? "Apagadas" : "\(Int(media)) % de media")
        .accessibilityAdjustableAction { _ = poco($0 == .increment ? 10 : -10, media, l) }
        .onDisappear { tanteo.suelta(); movidas.forEach { $0.suelta() } }
    }

    private func tantea(_ v: Double, _ l: [Aparato]) -> [Aparato] {
        if tanteo.valor == nil { movidas = l }
        let suyas = tanteo.valor == nil ? l : movidas
        suyas.forEach { $0.tantea(.brillo(v)) }
        return suyas
    }
    private func pon(_ v: Double, _ l: [Aparato]) {
        guard v != tanteo.valor else { return }
        let suyas = tantea(v, l)
        tanteo.mueve(v) { casa.brillo(suyas, $0) }
    }
    private func poco(_ d: Double, _ media: Double, _ l: [Aparato]) -> KeyPress.Result {
        guard d > 0 || (tanteo.valor ?? media) > 0 else { return .handled } // all off: down does not light them
        let v = ((tanteo.valor ?? media) + d).acotado(1, 100), suyas = tantea(v, l)
        tanteo.tecla(v) { casa.brillo(suyas, $0) }
        return .handled
    }
}

/// A device's setting or diagnostic: its name and how it is.
private struct LineaAparato: View {
    let id: String
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("LineaAparato")
        if let a = casa.aparato(id) {
            HStack(spacing: 12) {
                Text(a.real.nombre).font(Tipo.texto(14)).foregroundStyle(Color.hueso).lineLimit(1)
                if let s = casa.sala(a) { Text(s).meta().lineLimit(1) }
                Spacer(minLength: 12)
                if a.e.responde, let v = TextosCasa.valor(a.dibujo, a.e) { Text(v).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).monospacedDigit().lineLimit(1) }
                EstadoFicha(a: a).font(Tipo.texto(14)).lineLimit(1)
                BotonMas(a: a, tinta: .huesoTenue)
            }
            .padding(.leading, 14).frame(height: 36)
            .marcada(id, casa)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.veta).frame(height: 1) }
        }
    }
}
