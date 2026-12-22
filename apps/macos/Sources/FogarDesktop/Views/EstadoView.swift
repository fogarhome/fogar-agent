import FogarWire
import SwiftUI

/// Estado: does this Mac reach Fogar right now? The headline answers; the lienzo shows the real
/// path (this app → agent → gateway → its services) and which stretch fails; below, only what the
/// agent reported and, for an administrator, the gateway's own state («Tu gateway»).
struct EstadoView: View {
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @Environment(Conversacion.self) private var conv
    /// One new watch after a `forbidden`, until a read gets through again (never a loop).
    @State private var reintentado = false
    @State private var rechazo: WireActionRefusal?
    /// The watch turn of the `.task` that is running; `nil` once it ended.
    @State private var turnoVista: Int?

    var body: some View {
        let state = link.state
        let t = Textos.titular(state, retirado: link.accesoRetirado)
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Cabecera(titular: t, state: state, since: link.since)
                if state.status?.boot_mode == "safe" { ModoSeguro() }
                Lienzo(state: state)
                if let s = state.status { Datos(status: s) }
                if admin { TuGateway(casa: conv.link.casa, error: conv.link.casaError, rechazo: rechazo) }
            }
            .padding(.horizontal, 40)
            .padding(.top, 28)
            .padding(.bottom, 56)
            // The whole width, sidebar shown or hidden: no empty band on the right. Prose keeps
            // its own reading width (620).
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
        .navigationTitle("Estado")
        // The home's state only while this screen shows, for an administrator, on the conversation
        // connection (the one the agent pushes it to); a new connection needs a new watch.
        .task(id: Vigilancia(admin: admin, viva: conv.vivo)) { await vigilar() }
        .onChange(of: conv.link.casaError) { _, e in
            guard let e else { reintentado = false; return }
            // `forbidden`: the agent stopped the watch. Asked again once if the account still
            // says administrator; a second `forbidden` stays on screen.
            guard e == .forbidden, admin, conv.vivo, !reintentado else { return }
            reintentado = true
            // Only while this screen's watch is still the current one: after leaving Estado (or a
            // newer watch) the retry would leave the watch on.
            guard let turno = turnoVista else { return }
            let enlace = conv.link
            Task {
                guard turnoVista == turno else { return }
                if case .actionRefused(let r) = await enlace.vigilarCasa(true, turno: turno) { rechazo = r.reason }
            }
        }
    }

    private var admin: Bool { link.state.status?.account?.admin == true }

    private func vigilar() async {
        guard admin, conv.vivo else { return }
        let enlace = conv.link
        let turno = enlace.nuevoTurnoCasa()
        turnoVista = turno
        rechazo = nil
        if case .actionRefused(let r) = await enlace.vigilarCasa(true, turno: turno) { rechazo = r.reason }
        // Until the screen goes away or the key changes (no longer admin, connection lost).
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        if turnoVista == turno { turnoVista = nil }
        // The stop goes out only if no newer watch took the turn meanwhile.
        Task { await enlace.vigilarCasa(false, turno: turno) }
    }
}

private struct Vigilancia: Equatable {
    let admin: Bool
    let viva: Bool
}

private struct Cabecera: View {
    let titular: Textos.Titular
    let state: AgentState
    let since: Date
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @State private var trabajando = false
    @State private var error: String?

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(titular.titulo).titularFogar()
                    .fixedSize(horizontal: false, vertical: true)
                Text(titular.sub).font(Tipo.sub).foregroundStyle(Color.hueso)
                    .frame(maxWidth: 620, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.everyMinute) { tl in
                    Text(frescura(tl.date)).meta()
                }
                if let error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        EstadoIcono(tono: .bad, tam: 12)
                        Text(error).font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accion
        }
        // A failed click is about the pause it was made in, not whatever the link does next.
        .onChange(of: state) { error = nil }
    }

    @ViewBuilder private var accion: some View {
        switch state {
        case .live(let s) where s.phase == .notPaired:
            Button("Iniciar sesión") { nav.seccion = .iniciarSesion }
                .buttonStyle(Pildora(variante: .principal))
        case .live(let s) where s.link == "parked_repair":
            Button("Ir a Ajustes") {
                    nav.verCuenta = true
                    nav.seccion = .ajustes
                }
                .buttonStyle(Pildora(variante: .principal))
        case .live(let s) where s.link == "parked_missing_scope" || s.link == "parked_agent_refused" || s.link == "parked_upgrade_client":
            Button("Reconectar", action: reconectar)
                .buttonStyle(Pildora(variante: .principal))
                .disabled(trabajando)
        case .notRunning, .refused, .noLiveStatus, .unintelligible, .noVerificado:
            Button("Volver a llamar") { link.retryNow() }
                .buttonStyle(Pildora())
        default:
            EmptyView()
        }
    }

    private func reconectar() {
        trabajando = true
        error = nil
        Task {
            defer { trabajando = false }
            do { try await link.reconnect() } catch { self.error = Textos.falloReconectar(error) }
        }
    }

    private func frescura(_ ahora: Date) -> String {
        switch state {
        case .live: "En vivo desde el agente · \(Textos.desde(since, ahora: ahora))"
        case .looking: "Llamando al agente…"
        case .notRunning: "Sin respuesta del agente \(Textos.desde(since, ahora: ahora)) · la app vuelve a llamar sola"
        case .versionMismatch, .refused, .noLiveStatus, .unintelligible: "El agente contesta, pero no se entienden"
        case .noVerificado: "Lo que contesta no está verificado · la app no le envía nada"
        }
    }
}

private struct ModoSeguro: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Odd, not failed: said in words, no mark (status-marks).
            Text("El agente arrancó en modo seguro").font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
            Text("Se ha caído varias veces seguidas, así que espera un rato antes de cada arranque. Si sigue pasando, hay un fallo que corregir en el agente.")
                .font(Tipo.cuerpo).suave()
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: 620, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
        .accessibilityElement(children: .combine)
    }
}

// MARK: El camino — the dashboard's «Quién habla con quién», for this Mac

private enum Extremo: Hashable { case app, hub, gateway, servicio(String) }

private struct ExtremoKey: PreferenceKey {
    static let defaultValue: [Extremo: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Extremo: Anchor<CGRect>], nextValue: () -> [Extremo: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct Lienzo: View {
    let state: AgentState
    @Environment(Navegacion.self) private var nav

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Del Mac a tu casa").font(Tipo.h2).foregroundStyle(Color.hueso)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .trailing, spacing: 40) {
                HStack(alignment: .center, spacing: 24) {
                    nodoApp
                        .frame(maxWidth: 300)
                        .anchorPreference(key: ExtremoKey.self, value: .bounds) { [.app: $0] }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    hub
                        .frame(width: 168)
                        .anchorPreference(key: ExtremoKey.self, value: .bounds) { [.hub: $0] }
                    nodoGateway
                        .frame(maxWidth: 300)
                        .anchorPreference(key: ExtremoKey.self, value: .bounds) { [.gateway: $0] }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                // Behind the gateway: its services, each on its own thread from the gateway.
                if !servicios.isEmpty {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(servicios) { sv in
                            nodoServicio(sv)
                                .frame(maxWidth: 200)
                                .anchorPreference(key: ExtremoKey.self, value: .bounds) { [.servicio(sv.id): $0] }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Servicios del gateway")
                }
            }
            .padding(.vertical, 32)
            .frame(minHeight: 260)
            // Threads under the nodes, the living background under the threads.
            .backgroundPreferenceValue(ExtremoKey.self) { anchors in
                GeometryReader { geo in
                    Hilos(anchors: anchors, geo: geo, agente: agenteVivo, tramo: tramo, servicios: servicios)
                }
            }
            .background {
                FondoVivo(calor: encendido ? 0.5 : 0.3)
                    .padding(.horizontal, -40)
                    .padding(.bottom, -60)
            }
            Text("El hilo encendido es una conexión abriéndose ahora. La línea punteada es un tramo que no responde; se reintenta solo.")
                .meta()
                .frame(maxWidth: 620, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: WireStatus? { state.status }
    private var agenteVivo: Bool { status != nil }
    /// Only with a session: without one there is no gateway to hang them from.
    private var servicios: [Textos.Servicio] {
        guard let s = status, s.phase != .notPaired else { return [] }
        return Textos.servicios(s)
    }

    private func nodoServicio(_ sv: Textos.Servicio) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Estado(tono: Textos.tono(sv.estado), texto: sv.nombre)
                .font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
            Text(Textos.servicio(sv.estado)).meta().lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .nodo(encendido: sv.estado == .reconnecting, punteado: sv.estado == .unknown)
        .accessibilityElement(children: .combine)
    }
    private var encendido: Bool { status?.phase == .connecting }

    /// The agent → gateway stretch.
    private var tramo: Tramo {
        guard let s = status, s.phase != .notPaired else { return .ninguno }
        switch s.phase {
        case .ready: return .vivo
        case .connecting: return .encendido
        default: return .caido
        }
    }

    private var nodoApp: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Fogar Desktop").font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
            Text(status.map { "esta app · \(Textos.autenticacionCorta($0.peer_check))" } ?? "esta app")
                .meta().lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .nodo()
        .accessibilityElement(children: .combine)
    }

    private var hub: some View {
        VStack(spacing: 4) {
            LineaViva(pose: status?.phase == .ready ? .rest : .line, etiqueta: "Fogar. \(Textos.agente(state))")
                .opacity(agenteVivo ? 1 : 0.45)
            Text(Textos.agente(state)).meta().lineLimit(1)
                .accessibilityHidden(true) // the line's own label says it
        }
    }

    @ViewBuilder private var nodoGateway: some View {
        if let s = status, let g = s.gateway, s.phase != .notPaired {
            VStack(alignment: .leading, spacing: 2) {
                // The gateway's own stretch: a service down behind it is the services' tone, not its.
                Estado(tono: s.phase == .ready ? .ok : Textos.titular(state).tono, texto: g.name)
                    .font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                Text(Textos.estadoGateway(s)).meta().lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .nodo(encendido: s.phase == .connecting)
            .accessibilityElement(children: .combine)
        } else if status?.phase == .notPaired {
            Button { nav.seccion = .iniciarSesion } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sin gateway").font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                    Text("inicia sesión").meta()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .nodo(punteado: true)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Sin gateway. Iniciar sesión")
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tu gateway").font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.huesoSuave)
                Text(state == .notRunning ? "sin noticias: el agente no contesta" : "sin noticias del agente").meta().lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .nodo(punteado: true)
            .accessibilityElement(children: .combine)
        }
    }
}

private enum Tramo { case vivo, encendido, caido, ninguno }

/// The threads: hairline when alive, dashed when a stretch does not answer, ember while opening.
private struct Hilos: View {
    let anchors: [Extremo: Anchor<CGRect>]
    let geo: GeometryProxy
    let agente: Bool
    let tramo: Tramo
    let servicios: [Textos.Servicio]
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        if let a = anchors[.app], let h = anchors[.hub], let g = anchors[.gateway] {
            let ra = geo[a], rh = geo[h], rg = geo[g]
            let y = rh.midY - 10 // the word's centre, above its caption
            let p1 = CGPoint(x: ra.maxX, y: ra.midY), q1 = CGPoint(x: rh.minX - 12, y: y)
            let p2 = CGPoint(x: rh.maxX + 12, y: y), q2 = CGPoint(x: rg.minX, y: rg.midY)
            ZStack {
                hilo(p1, q1, caido: !agente)
                if tramo != .ninguno {
                    hilo(p2, q2, caido: tramo == .caido)
                    curva(p2, q2)
                        .stroke(LinearGradient(colors: [.ascua, .llama, .chispa], startPoint: .leading, endPoint: .trailing),
                                lineWidth: 2.5)
                        .opacity(tramo == .encendido ? 1 : 0)
                        .animation(reduce ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.3), value: tramo)
                }
                puerto(q1, on: false)
                if tramo != .ninguno { puerto(p2, on: tramo == .encendido) }
                // Gateway → each service, downwards. Dashed when the service does not answer or
                // nothing is known (the gateway itself unreachable included); ember while it reconnects.
                let pg = CGPoint(x: rg.midX, y: rg.maxY)
                ForEach(servicios) { sv in
                    if let ancla = anchors[.servicio(sv.id)] {
                        let rs = geo[ancla]
                        let qs = CGPoint(x: rs.midX, y: rs.minY)
                        let vivo = tramo == .vivo && (sv.estado == .up || sv.estado == .degraded)
                        curvaV(pg, qs).stroke(vivo ? Color.hilo : Color.hiloCaido,
                                              style: StrokeStyle(lineWidth: 1.5, dash: vivo ? [] : [5, 6]))
                        if tramo == .vivo && sv.estado == .reconnecting {
                            curvaV(pg, qs).stroke(LinearGradient(colors: [.ascua, .llama, .chispa], startPoint: .top, endPoint: .bottom),
                                                  lineWidth: 2.5)
                        }
                    }
                }
                if !servicios.isEmpty { puerto(pg, on: false) }
            }
            .accessibilityHidden(true)
        }
    }

    /// The vertical S of a gateway → service thread.
    private func curvaV(_ a: CGPoint, _ b: CGPoint) -> Path {
        Path { p in
            let m = (a.y + b.y) / 2
            p.move(to: a)
            p.addCurve(to: b, control1: CGPoint(x: a.x, y: m), control2: CGPoint(x: b.x, y: m))
        }
    }

    private func curva(_ a: CGPoint, _ b: CGPoint) -> Path {
        Path { p in
            let m = (a.x + b.x) / 2
            p.move(to: a)
            p.addCurve(to: b, control1: CGPoint(x: m, y: a.y), control2: CGPoint(x: m, y: b.y))
        }
    }

    private func hilo(_ a: CGPoint, _ b: CGPoint, caido: Bool) -> some View {
        curva(a, b).stroke(caido ? Color.hiloCaido : Color.hilo,
                           style: StrokeStyle(lineWidth: 1.5, dash: caido ? [5, 6] : []))
    }

    private func puerto(_ c: CGPoint, on: Bool) -> some View {
        Circle().fill(on ? Color.chispa : Color.hiloCaido).frame(width: 5, height: 5).position(c)
    }
}

// MARK: Lo que sabe el agente

private struct Datos: View {
    let status: WireStatus

    var body: some View {
        // Side by side when the detail is wide enough; stacked in a narrow one (a 940 window with
        // the sidebar shown leaves 700 pt), so nothing is cut off.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 40) { tabla; cifras }
            VStack(alignment: .leading, spacing: 40) { tabla; cifras }
        }
    }

    private var tabla: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(status.gateway.map { "Este Mac en \($0.name)" } ?? "Este Mac y el agente")
                .font(Tipo.h2).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                if let g = status.gateway {
                    Fila(clave: "Dirección", valor: g.address, seleccionable: true)
                    Fila(clave: "Nombre en el gateway", valor: g.client_name)
                    Fila(clave: "Versión del gateway", valor: g.version)
                }
                Fila(clave: "Cómo se autenticó esta app", valor: Textos.autenticacion(status.peer_check))
                Fila(clave: "Arranque del agente", valor: Textos.arranque(status.boot_mode))
            }
        }
        // Ideal 380: ViewThatFits stacks below a fixed 820, not whenever a long value is unwrapped.
        .frame(minWidth: 380, idealWidth: 380, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var cifras: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Desde que arrancó el agente").font(Tipo.h2).foregroundStyle(Color.hueso)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                Cifra(valor: status.sessions, texto: status.sessions == 1 ? "sesión con el gateway" : "sesiones con el gateway")
                Rectangle().fill(Color.veta).frame(width: 1)
                Cifra(valor: status.turns_completed, texto: status.turns_completed == 1 ? "turno completado" : "turnos completados")
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
        }
        .frame(width: 400)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Tu gateway — the dashboard's «Sistema», for an administrator

private struct TuGateway: View {
    let casa: EstadoSistema?
    let error: WireSystemStateError?
    let rechazo: WireActionRefusal?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tu gateway").font(Tipo.h2).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            if let aviso = rechazo.map(Textos.rechazoCasa) ?? error.map(Textos.falloCasa) {
                // Discreet: the last read (if any) stays below it.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    EstadoIcono(tono: .bad, tam: 12)
                    Text(aviso).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if let c = casa {
                VStack(spacing: 0) {
                    if let v = c.gateway?.version { Fila(clave: "Versión", valor: v) }
                    if let s = c.gateway?.uptime_s {
                        Fila(clave: "Encendido", valor: Textos.desde(Date(timeIntervalSinceNow: -s)))
                    }
                    servicio("OpenClaw", c.services?.orchestrator)
                    servicio("Transcripción", c.services?.stt)
                    servicio("Voz", c.services?.tts)
                    if let ha = c.home_assistant {
                        let conectado = ha.connected == true
                        Fila(clave: "Home Assistant",
                             valor: conectado ? "Conectado" + (ha.ha_version.map { " · versión \($0)" } ?? "") : "Sin conectar",
                             tono: conectado ? .ok : .off)
                    }
                    if let n = c.sesionesActivas {
                        Fila(clave: "Sesiones activas", valor: n.formatted(.number.locale(Locale(identifier: "es_ES"))),
                             nota: aparatos(c.aparatos))
                    }
                }
            } else if error == nil && rechazo == nil {
                Text("Pidiendo su estado al gateway…").meta()
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func servicio(_ nombre: String, _ s: EstadoSistema.Servicio?) -> some View {
        if let s {
            Fila(clave: nombre,
                 valor: Textos.servicio(s.estado) + (s.provider.map { " · \($0)" } ?? ""),
                 tono: Textos.tono(s.estado),
                 nota: s.last_error.flatMap { $0.isEmpty ? nil : "Último error: \($0)" })
        }
    }

    /// «Mac de Sito, Cocina, Salón y 2 más»; `nil` when the gateway sent no list.
    private func aparatos(_ nombres: [String]) -> String? {
        guard !nombres.isEmpty else { return nil }
        let vistos = Array(nombres.prefix(4))
        let resto = nombres.count - vistos.count
        return resto > 0 ? vistos.joined(separator: ", ") + " y \(resto) más" : Textos.enumerar(vistos)
    }
}

private struct Fila: View {
    let clave: String
    let valor: String
    var seleccionable = false
    /// The value as a state (icon, colour and words) instead of plain text.
    var tono: Tono? = nil
    /// A quieter line under the value (a service's last error, the devices of the sessions).
    var nota: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(clave).font(Tipo.texto(14)).foregroundStyle(Color.huesoTenue)
                .frame(width: 200, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let tono { Estado(tono: tono, texto: valor) }
                    else if seleccionable { Text(valor).textSelection(.enabled) } else { Text(valor) }
                }
                .font(Tipo.cuerpo).foregroundStyle(Color.hueso).monospacedDigit()
                if let nota { Text(nota).meta().fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) { Rectangle().fill(Color.veta).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

/// Cifra: big tabular Figtree number over its label.
private struct Cifra: View {
    let valor: Int
    let texto: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(valor.formatted(.number.locale(Locale(identifier: "es_ES"))))
                .font(Tipo.cifra).monospacedDigit().tracking(-0.32).foregroundStyle(Color.hueso)
                .contentTransition(.numericText(value: Double(valor)))
            Text(texto).font(Tipo.texto(14)).foregroundStyle(Color.huesoTenue)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
