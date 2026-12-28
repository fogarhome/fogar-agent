import ApplicationServices
import FogarWire
import SwiftUI

/// Conexión: does Fogar work from this Mac, where it breaks, and what this Mac allows it. The rest
/// of what the agent and the gateway tell is folded in «Detalles técnicos».
struct AjustesConexion: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @State private var c: Comprobacion?
    @State private var rechazo: WireActionRefusal?
    @State private var sesiones = false
    @State private var nombres: NombresAparatos?
    /// Whose what is on the page is (`AgentLink.duena`).
    @State private var duena: String?

    private struct Clave: Equatable {
        let lista: Bool
        let duena: String?
        let permisos: [String]
    }

    private var veEstado: Bool { link.puede("status") && link.state.status?.phase == .ready }

    var body: some View {
        let _ = cuerpo("AjustesConexion")
        Group {
            if sesiones { PaginaSesiones(nombres: nombres) { sesiones = false } } else { pagina }
        }
        .modifier(VigilaCasa(rechazo: $rechazo))
        .task(id: Clave(lista: link.state.status?.phase == .ready, duena: AgentLink.duena(link.state), permisos: link.state.status?.account?.permissions ?? [])) {
            if !Self.sigueEnSesiones(link.state, de: duena) { sesiones = false }
            let d = AgentLink.duena(link.state)
            // Another account: nothing of the one before stays.
            if c == nil || (d != nil && d != duena) {
                (c, nombres) = (Comprobacion(link.pasarela), NombresAparatos(link.pasarela))
                duena = d
            }
            await mirar(pedido: false)
        }
        // What each device is: the state does not tell.
        .modifier(BuscaNombres(nombres: nombres, ids: Set((conv.link.casa?.sessions ?? []).compactMap(\.client_id))))
    }

    /// Only another account, or one that may not see them, leaves the sessions: not an agent that
    /// restarts and cannot say yet whose they are.
    static func sigueEnSesiones(_ s: AgentState, de duena: String?) -> Bool {
        guard let d = AgentLink.duena(s) else { return true }
        return d == duena && s.status?.account?.permissions.contains("status") != false
    }

    private var pagina: some View {
        let casa = estadoCasa
        let t = Textos.conexion(link.state, retirado: link.accesoRetirado, voz: c?.voz, casa: casa)
        return Pagina(titulo: "Conexión") {
            Situacion(titular: t, c: c) { await mirar(pedido: true) }
            if link.state.status?.boot_mode == "safe" { ModoSeguro() }
            let averias = Textos.averias(veEstado ? conv.link.casa : nil)
            if !averias.isEmpty { QueFalla(averias: averias) }
            DibujoConexion(state: link.state, voz: c?.voz, casa: casa, desde: Textos.fecha(conv.link.casa?.home_assistant?.since))
            if veEstado {
                ConectadosAhora(rechazo: rechazo, aparatos: nombres?.aparatos) { sesiones = true }
                DesdeQueSeEncendio()
            }
            EsteMac()
            UltimosCortes()
            Plegable(titulo: "Detalles técnicos") {
                DetallesTecnicos()
            }
        }
    }

    /// The live state wins over the page's own reading, which is from when it opened.
    private var estadoCasa: String? {
        guard link.state.status?.phase == .ready else { return nil }
        return Textos.estadoCasa(vivo: conv.link.casa?.home_assistant, leido: c?.casa)
    }

    private func mirar(pedido: Bool) async {
        guard let c, pedido || link.state.status?.phase == .ready else { return }
        await c.mirar(casa: link.puede("house.view"), estado: link.puede("status"), pedido: pedido)
    }
}

/// The answer, and the one thing to do about it.
private struct Situacion: View {
    let titular: Textos.Titular
    let c: Comprobacion?
    let comprobar: () async -> Void
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @Environment(\.ventanaVisible) private var visible
    @State private var trabajando = false
    @State private var error: String?

    /// Then «Reconectar OpenClaw» is the thing to do, right below.
    private var openClawCae: Bool { link.puede("settings") && [.down, .reconnecting].contains(link.state.status?.orchestrator) }

    var body: some View {
        let _ = cuerpo("Situacion")
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(titular.titulo).font(Tipo.texto(18, peso: 600)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
                Text(titular.sub).font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave)
                if let e = error ?? c?.fallo { FraseFallo(texto: e) } else if let a = c?.aviso { Text(a).meta() }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            accion
        }
        // A failed click is about the pause it was made in, not whatever the link does next.
        .onChange(of: link.state) { error = nil }
        // Not while hidden: the state is not watched then, and the headline knows less.
        .onChange(of: titular.titulo) { _, t in if visible { AccessibilityNotification.Announcement(t).post() } }
        .onChange(of: c?.aviso) { _, a in if let a { AccessibilityNotification.Announcement(a).post() } }
        .onChange(of: error ?? c?.fallo) { _, e in if let e { AccessibilityNotification.Announcement(e).post() } }
    }

    @ViewBuilder private var accion: some View {
        switch link.state {
        case .live(let s) where s.phase == .notPaired:
            Button("Iniciar sesión") { nav.ir(.iniciarSesion) }.buttonStyle(Pildora(variante: .principal, pequena: true))
        case .live(let s) where s.link == "parked_repair":
            Button("Ir a Cuenta") { nav.abrirAjustes(.cuenta) }.buttonStyle(Pildora(variante: .principal, pequena: true))
        case .live(let s) where s.link == "parked_missing_scope" || s.link == "parked_agent_refused" || s.link == "parked_upgrade_client":
            Button("Reconectar", action: reconectar)
                .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: trabajando)).disabled(trabajando)
        case .live:
            let mira = c?.mirando == true
            Button(mira ? "Comprobando…" : "Volver a comprobar") { Task { await comprobar() } }
                .buttonStyle(Pildora(variante: titular.tono == .bad && !mira && !openClawCae ? .principal : .discreto, pequena: true, ocupado: mira)).disabled(mira)
        case .notRunning, .refused, .noLiveStatus, .unintelligible, .noVerificado:
            Button("Volver a comprobar") { link.retryNow() }.buttonStyle(Pildora(pequena: true))
        case .looking, .versionMismatch:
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
}

private struct ModoSeguro: View {
    var body: some View {
        let _ = cuerpo("ModoSeguro")
        Grupo {
            // Odd, not failed: said in words, no mark (status-marks).
            FilaAjuste(titulo: "El agente arrancó en modo seguro",
                       detalle: "Se ha caído varias veces seguidas, así que espera un rato antes de cada arranque. Si sigue pasando, hay un fallo que corregir en el agente.",
                       fuerte: true) {}
        }
    }
}

// MARK: One line: the gateway, this Mac and the home

private struct DibujoConexion: View {
    let state: AgentState
    let voz: Comprobacion.Voz?
    let casa: String?
    let desde: Date?
    @Environment(AgentLink.self) private var link

    private enum Tramo { case vivo, caido, apagado }

    private static let caja = CGRect(x: 0, y: 44, width: 720, height: 113)
    private static let altavoz = "M34 140V100Q34 92 42 92H64Q72 92 72 100V140Q72 148 64 148H42Q34 148 34 140M72 140Q72 148 80 148H112"
    /// OpenClaw's body (Ajustes › Orquestador), in the speaker's place while it is what fails.
    private static let openclaw = "M34 148H40C50 148 50 140 45 135C39.2 129.3 37.4 120.7 40.5 113.2C43.6 105.6 50.9 100.7 59 100.7C67.1 100.7 74.4 105.6 77.5 113.2C80.6 120.7 78.8 129.3 73 135C68 140 68 148 78 148H112M52 120V124M66 120V124"
    private static let gateway = "M112 148V84L142 62V84L172 62V84L202 62V148H276"
    private static let ventanas = "M126 148V122H146V148M160 104H188V120H160ZM174 104V120"
    private static let mac = "M276 148Q284 148 286 142Q288 138 294 138H300V72Q300 64 308 64H412Q420 64 420 72V138H426Q432 138 434 142Q436 148 444 148M294 138H426"
    private static let efe = "M338 94C348 92 358 98 366 99C374 100 382 100 384 96C386 92 383 90 380 90C374 90 370 95 369 100C367 106 368 111 367 116C366 123 360 127 352 127C344 127 338 123 336 117M357 109H377"
    private static let hogar = "M444 148H548V94L600 50L620 67V54H632V77L652 94V148H548"
    private static let puerta = "M588 148V120Q588 110 600 110Q612 110 612 120V148"

    private var status: WireStatus? { state.status }

    /// This Mac to the gateway.
    private var tramoGateway: Tramo {
        guard let s = status, s.phase != .notPaired, s.phase != .stopping else { return .apagado }
        switch s.phase {
        case .ready: return .vivo
        case .connecting: return .apagado
        default: return .caido
        }
    }

    private var openClawCae: Bool { tramoGateway == .vivo && [.down, .reconnecting].contains(status?.orchestrator) }

    /// What answers behind the gateway: the voice, or OpenClaw when it is the one down.
    private var tramoVoz: Tramo {
        guard tramoGateway == .vivo, let s = status else { return tramoGateway }
        if openClawCae { return .caido }
        let e = [(s.transcriber, voz?.stt?.apagado == true), (s.tts, voz?.tts?.apagado == true)].filter { !$0.1 }.map(\.0)
        if e.contains(where: { $0 == .down || $0 == .reconnecting }) { return .caido }
        return e.contains { $0 == .up || $0 == .degraded } ? .vivo : .apagado
    }

    private var tramoCasa: Tramo {
        switch casa {
        case "ready", "syncing": .vivo
        case "unavailable", "auth_invalid": .caido
        default: .apagado
        }
    }

    var body: some View {
        let _ = cuerpo("DibujoConexion")
        VStack(spacing: 0) {
            ZStack {
                trazo(openClawCae ? Self.openclaw : Self.altavoz, tramoVoz)
                if !openClawCae { fino(Self.circulos, tramoVoz) }
                trazo(Self.gateway, tramoGateway)
                fino(Trazo.leer(Self.ventanas), tramoGateway)
                trazo(Self.mac, .vivo)
                fino(Trazo.leer(Self.efe), .vivo)
                trazo(Self.hogar, tramoCasa)
                fino(Trazo.leer(Self.puerta), tramoCasa)
                // Where it is cut, at the stretch that broke.
                if tramoGateway == .caido { corte(236) } else if tramoVoz == .caido { corte(85) }
                if tramoCasa == .caido { corte(470) }
            }
            .aspectRatio(Self.caja.width / Self.caja.height, contentMode: .fit)
            .padding(.top, 44)
            .accessibilityHidden(true)
            HStack(alignment: .top, spacing: 0) {
                pie(status?.phase == .notPaired ? "Sin sesión" : status?.gateway?.name ?? "Tu gateway", textoGateway, mal: tramoGateway == .caido || tramoVoz == .caido)
                pie("Este Mac", status == nil && state != .looking ? "Fogar no está en marcha aquí" : "", mal: false)
                TimelineView(.everyMinute) { t in
                    pie(status?.account.flatMap { $0.home.isEmpty ? nil : $0.home } ?? "Tu casa",
                        status?.phase == .ready && casa == nil ? (link.puede("house.view") || link.puede("status") ? "Sin noticias de la casa" : "Tu cuenta no puede ver su estado") : Textos.casaConectada(casa, desde: desde, ahora: t.date), mal: tramoCasa == .caido)
                }
            }
            .padding(.top, 12).padding(.bottom, 14)
        }
        .background {
            HStack(spacing: 0) {
                Color.clear
                EntreCeldas()
                Color.clear
                EntreCeldas()
                Color.clear
            }
        }
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.vidrioFino))
        .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
    }

    private var textoGateway: String {
        guard let s = status else { return "" }
        switch s.phase {
        case .ready:
            if openClawCae { return "OpenClaw no responde" }
            if tramoVoz != .caido { return "Conectado" }
            let caidos = Textos.servicios(s).filter { $0.id != "orchestrator" && ($0.estado == .down || $0.estado == .reconnecting) }
            return caidos.count == 1 ? "\(caidos[0].nombre): no responde" : "La transcripción y la voz no responden"
        case .connecting: return "Conectando…"
        case .reconnecting: return "Sin conexión"
        case .notPaired: return "Inicia sesión para conectar"
        case .parked: return "En pausa"
        case .stopping: return "Deteniéndose"
        }
    }

    private func pie(_ nombre: String, _ texto: String, mal: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: nombre).font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso).lineLimit(1).truncationMode(.middle).help(nombre)
            if !texto.isEmpty {
                Text(texto).font(Tipo.texto(13, peso: mal ? 550 : 400)).foregroundStyle(mal ? Color.error : .huesoSuave)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private static let circulos: Path = {
        var p = Path(ellipseIn: CGRect(x: 42, y: 115, width: 22, height: 22))
        p.addEllipse(in: CGRect(x: 49, y: 100, width: 8, height: 8))
        return p
    }()

    private func color(_ t: Tramo) -> Color { t == .vivo ? .hueso : t == .caido ? .error : .huesoTenue }

    private func trazo(_ d: String, _ t: Tramo) -> some View {
        FormaTrazo(d: d, caja: Self.caja)
            .stroke(color(t), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round, dash: t == .vivo ? [] : [4, 5]))
    }

    private func fino(_ p: Path, _ t: Tramo) -> some View {
        EnCaja(trazado: p, caja: Self.caja)
            .stroke(color(t), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: t == .vivo ? [] : [3, 4]))
    }

    private func corte(_ x: Int) -> some View {
        FormaTrazo(d: "M\(x) 154L\(x + 8) 142M\(x + 8) 154L\(x + 16) 142", caja: Self.caja)
            .stroke(Color.error, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
    }
}

/// A ready path, placed like a `FormaTrazo`.
private nonisolated struct EnCaja: Shape {
    let trazado: Path
    let caja: CGRect
    func path(in rect: CGRect) -> Path {
        let e = rect.height / caja.height
        return trazado.applying(CGAffineTransform(translationX: rect.midX - caja.midX * e, y: rect.minY - caja.minY * e).scaledBy(x: e, y: e))
    }
}

// MARK: This Mac

private struct EsteMac: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(ServicioAgente.self) private var servicio
    @State private var escribe = AXIsProcessTrusted()
    @State private var confirmar = false

    var body: some View {
        let _ = cuerpo("EsteMac")
        Grupo(titulo: "Este Mac") {
            microfono
            Separador()
            if escribe { permitido("Escribir en otras apps") } else {
                FilaAjuste(titulo: "Escribir en otras apps", detalle: "Sin este permiso, el dictado solo se copia al portapapeles.") {
                    abrir("Privacy_Accessibility")
                }
            }
            Separador()
            segundoPlano
        }
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in escribe = AXIsProcessTrusted() }
        .confirmationDialog("¿Quitar Fogar del arranque?", isPresented: $confirmar) {
            Button("Quitar", role: .destructive) { Task { await servicio.quitar() } }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se para ahora mismo: en este Mac no podrás hablar con Fogar, dictar ni recibir avisos hasta que lo vuelvas a poner.")
        }
    }

    @ViewBuilder private var microfono: some View {
        switch conv.cabecera?.mic {
        case .granted: permitido("Micrófono")
        case .denied:
            FilaAjuste(titulo: "Micrófono", detalle: "Sin este permiso no puedes hablarle a Fogar desde este Mac.") { abrir("Privacy_Microphone") }
        case .restricted: FilaAjuste(titulo: "Micrófono", detalle: "Este Mac no deja usarlo: lo limita quien lo administra.") {}
        case .notDetermined: FilaAjuste(titulo: "Micrófono", detalle: "Se te pedirá permiso la primera vez que hables.") {}
        case .unknown, nil: FilaAjuste(titulo: "Micrófono", detalle: "Aún no se sabe: lo dice el agente cuando está en marcha.") {}
        }
    }

    private func permitido(_ titulo: String) -> some View {
        FilaAjuste(titulo: titulo) { Text("Permitido").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave) }
            .accessibilityElement(children: .combine)
    }

    private func abrir(_ panel: String) -> some View {
        Button("Abrir Ajustes del Sistema") {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(panel)") { NSWorkspace.shared.open(u) }
        }
        .buttonStyle(Pildora(pequena: true))
    }

    @ViewBuilder private var segundoPlano: some View {
        let nombre = "Fogar en segundo plano"
        switch servicio.estado {
        case .activo:
            FilaAjuste(titulo: nombre, detalle: link.state.status == nil ? Textos.agenteTitulo(.activo, enlace: link.state) : "Arranca con el Mac y mantiene la conexión.",
                       fallo: servicio.error) {
                Button("Quitar del arranque…") { confirmar = true }
                    .buttonStyle(Pildora(pequena: true, ocupado: servicio.trabajando)).disabled(servicio.trabajando)
            }
        case .pendienteAprobacion:
            FilaAjuste(titulo: nombre, fallo: servicio.error ?? Textos.servicioAgente(.pendienteAprobacion)) {
                Button("Abrir Ítems de inicio…") { servicio.abrirItemsDeInicio() }.buttonStyle(Pildora(variante: .principal, pequena: true))
            }
        case .desactivado, .noEncontrado:
            FilaAjuste(titulo: nombre, fallo: servicio.error ?? servicio.estado.map(Textos.servicioAgente)) {
                Button("Poner en el arranque") { Task { await servicio.registrar() } }
                    .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: servicio.trabajando)).disabled(servicio.trabajando)
            }
        case .noIncluido: FilaAjuste(titulo: nombre, detalle: Textos.servicioAgente(.noIncluido)) {}
        case nil: FilaAjuste(titulo: nombre, detalle: "Mirando si está puesto…") {}
        }
    }
}

// MARK: Detalles técnicos

/// The times this Mac was without the gateway: over, and long enough to have been noticed.
private struct UltimosCortes: View {
    @Environment(AgentLink.self) private var link

    var body: some View {
        let _ = cuerpo("UltimosCortes")
        if let s = link.state.status, !s.outages.isEmpty {
            Grupo(titulo: "Últimos cortes", pie: "Los de un minuto o más, desde que Fogar arrancó en este Mac.") {
                ForEach(s.outages, id: \.self) { o in
                    if o != s.outages.first { Separador() }
                    FilaDato(titulo: "Conexión con \(s.gateway?.name ?? "Fogar")", valor: Textos.corte(o))
                }
            }
        }
    }
}

private struct DetallesTecnicos: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("DetallesTecnicos")
        let casa = conv.link.casa
        VStack(alignment: .leading, spacing: 24) {
            if let s = link.state.status, s.gateway != nil || casa != nil {
                Grupo(titulo: "Gateway") {
                    lista(gateway(s, casa))
                }
            }
            Grupo(titulo: "Este Mac y su agente") { lista(agente) }
        }
    }

    private struct Dato: Identifiable {
        let id: String
        let valor: String
        var nota: String?
    }

    private func gateway(_ s: WireStatus, _ c: EstadoSistema?) -> [Dato] {
        var f: [Dato] = []
        if let g = s.gateway {
            f.append(Dato(id: "Dirección", valor: g.address))
            f.append(Dato(id: "Nombre de este Mac", valor: g.client_name))
        }
        if let v = c?.gateway?.version ?? s.gateway?.version { f.append(Dato(id: "Versión del gateway", valor: v)) }
        if let t = c?.gateway?.uptime_s { f.append(Dato(id: "Encendido", valor: Textos.desde(Date(timeIntervalSinceNow: -t)))) }
        if s.phase == .ready {
            func servicio(_ nombre: String, _ vivo: WireService, _ d: EstadoSistema.Servicio?) {
                f.append(Dato(id: nombre, valor: Textos.servicio(d?.estado ?? vivo) + (d?.provider.map { " · \($0)" } ?? ""),
                              nota: d?.last_error.flatMap { $0.isEmpty ? nil : "Último error: \($0)" }))
            }
            if let o = c?.services?.orchestrator { servicio("OpenClaw", o.estado, o) }
            servicio("Transcripción", s.transcriber, c?.services?.stt)
            servicio("Voz", s.tts, c?.services?.tts)
        }
        if let ha = c?.home_assistant {
            f.append(Dato(id: "Home Assistant", valor: ha.connected == true ? "Conectado" + (ha.ha_version.map { " · versión \($0)" } ?? "") : "Sin conectar"))
        }
        return f
    }

    private var agente: [Dato] {
        var f = [Dato(id: "En este estado", valor: Textos.desde(link.since))]
        if let s = link.state.status {
            f.append(Dato(id: "Cómo se identifica esta app", valor: Textos.autenticacion(s.peer_check)))
            f.append(Dato(id: "Arranque del agente", valor: Textos.arranque(s.boot_mode)))
            f.append(Dato(id: "Conexiones desde que arrancó", valor: "\(s.sessions)"))
            f.append(Dato(id: "Respuestas desde que arrancó", valor: "\(s.turns_completed)"))
        }
        f.append(Dato(id: "Protocolo", valor: "v\(ipcVersion)"))
        f.append(Dato(id: "Socket", valor: link.socketPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")))
        return f
    }

    private func lista(_ filas: [Dato]) -> some View {
        ForEach(filas) { d in
            if d.id != filas.first?.id { Separador() }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(d.id).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                    Spacer(minLength: 8)
                    Text(verbatim: d.valor).font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.hueso)
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                if let n = d.nota { Text(verbatim: n).meta().textSelection(.enabled) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .modifier(EnFila())
            .accessibilityElement(children: .combine)
        }
    }
}

extension Textos {
    /// The state in a few words. launchd having it registered does not mean it answers.
    static func agenteTitulo(_ e: EstadoServicio, enlace: AgentState) -> String {
        switch e {
        case .activo: if case .live = enlace { "En marcha" } else { titular(enlace).titulo }
        case .pendienteAprobacion: "Falta tu permiso"
        case .desactivado: "Sin registrar"
        case .noEncontrado: "macOS no lo encuentra"
        case .noIncluido: "Se arranca aparte"
        }
    }
}
