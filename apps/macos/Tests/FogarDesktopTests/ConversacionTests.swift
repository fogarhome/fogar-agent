import AppKit
import FogarWire
import Foundation
import SwiftUI
import Testing
@testable import FogarDesktop

nonisolated func turno(_ id: String, _ source: WireSource = .mine, outcome: WireOutcome? = nil, reply: String = "") -> WireTurn {
    WireTurn(turn_id: id, source: source, by_name: nil, by_self: source == .mine, reply: reply,
             progress: outcome == nil ? .thinking : nil, tool: nil, outcome: outcome, error_code: nil, history_id: nil, steps: [])
}

nonisolated func mensaje(_ texto: String, _ state: WireMessageState = .delivered, mio: Bool = true,
                         de: String? = nil, codigo: String? = nil) -> WireMessage {
    WireMessage(id: "m-\(texto)", text: texto, mine: mio, from_name: de, state: state, error_code: codigo, history_id: nil, attachments: [])
}

/// A view: `entradas` in order (messages and turns), or just `turns`.
nonisolated func vista(_ turns: [WireTurn] = [], entradas: [WireEntry] = [], id: String? = "c1",
                       activity: WireActivity = .idle, live: String = "", draft: String? = nil,
                       mic: WireMic = .granted, transcriber: WireService = .up, notice: WireNotice? = nil,
                       soloLectura: Bool = false, agentes: [String] = [], porDefecto: String? = nil,
                       avisos: Bool? = nil, masAntiguos: Bool = false, desde: String? = nil,
                       escucha: WireListenView? = nil, aprendido: WireLearned? = nil,
                       carga: WireListState = .ready) -> WireConversation {
    WireConversation(id: id, activity: activity, live: live, draft: draft, entries: entradas + turns.map { .turn($0) },
                     state: carga, mic: mic, transcriber: transcriber, notice: notice, read_only: soloLectura,
                     agents: agentes, default_agent: porDefecto, notify_device: avisos, has_older: masAntiguos,
                     older_from: desde, listen: escucha, learned: aprendido)

}

/// A history entry (its history id is its text), as the agent's view and the older pages carry them.
nonisolated func pasado(_ texto: String) -> WireEntry {
    .message(WireMessage(id: "", text: texto, mine: false, from_name: nil, state: .past, error_code: nil, history_id: texto, attachments: []))
}

nonisolated func resumen(_ id: String, _ titulo: String?, enMarcha: Bool = false) -> WireSummary {
    WireSummary(id: id, title: titulo, private: true, last_turn_at: nil, running: enMarcha, group: nil, agent: nil, device: nil, deleting: false)
}

/// «Escuchar» (v8): which replies offer it, and which one the view's `listen` names.
@Suite struct EscucharRespuestas {
    func historia(_ id: String, reply: String = "Hecho.") -> WireTurn {
        WireTurn(turn_id: "", source: .mine, by_name: nil, by_self: false, reply: reply, progress: nil, tool: nil,
                 outcome: .done, error_code: nil, history_id: id, steps: [])
    }

    @Test func soloRespuestasTerminadasConTexto() {
        #expect(Conversacion.escuchable(turno("t1", outcome: .done, reply: "Hola")))
        #expect(Conversacion.escuchable(historia("h1")))
        #expect(Conversacion.escuchable(turno("t1", outcome: .interrupted, reply: "A medias")))
        #expect(!Conversacion.escuchable(turno("t1", reply: "Escribiendo")), "still running")
        #expect(!Conversacion.escuchable(turno("t1", outcome: .cancelled)), "no text")
        #expect(!Conversacion.escuchable(turno("t1", outcome: .error)), "no text")
        #expect(!Conversacion.escuchable(historia("", reply: "x").sinIds), "nothing to name it by")
    }

    /// A turn split by a steered message (S4 PR 7): only its last part offers «Escuchar».
    @Test func soloLaUltimaParteDeUnTurnoPartido() {
        let e: [WireEntry] = [.turn(turno("t1", outcome: .done, reply: "uno")), .message(mensaje("¿y?")),
                              .turn(turno("t1", outcome: .done, reply: "dos")), .turn(historia("h1"))]
        #expect(Conversacion.sigueMasAbajo(e, en: 0))
        #expect(!Conversacion.sigueMasAbajo(e, en: 2))
        #expect(!Conversacion.sigueMasAbajo(e, en: 3), "history has no live id")
        #expect(!Conversacion.sigueMasAbajo(e, en: 9))
    }

    @Test func laEscuchaSeEmparejaPorSuId() {
        let vivo = turno("t3", outcome: .done, reply: "Hola")
        let viejo = historia("h7")
        let suena = WireListenView(conversation: "c1", turn_id: "t3", history_id: nil, state: .loading)
        #expect(Conversacion.escucha(de: vivo, en: suena, conversacion: "c1") == .loading)
        #expect(Conversacion.escucha(de: viejo, en: suena, conversacion: "c1") == nil)
        let deHistoria = WireListenView(conversation: "c1", turn_id: nil, history_id: "h7", state: .noVoice)
        #expect(Conversacion.escucha(de: viejo, en: deHistoria, conversacion: "c1") == .noVoice)
        #expect(Conversacion.escucha(de: vivo, en: deHistoria, conversacion: "c1") == nil)
        #expect(Conversacion.escucha(de: vivo, en: nil, conversacion: "c1") == nil)
        // The core echoes both ids once it knows the live reply's history id: either one matches.
        let ambos = WireListenView(conversation: "c1", turn_id: "t3", history_id: "h9", state: .playing)
        #expect(Conversacion.escucha(de: vivo, en: ambos, conversacion: "c1") == .playing)
        // The live reply re-read as history (no run id any more) still matches by its history id.
        #expect(Conversacion.escucha(de: historia("h9"), en: ambos, conversacion: "c1") == .playing)
        #expect(Conversacion.escucha(de: viejo, en: ambos, conversacion: "c1") == nil)
        // Another conversation's listen never names a row here (it plays on there).
        #expect(Conversacion.escucha(de: vivo, en: suena, conversacion: "c2") == nil)
        #expect(Conversacion.escucha(de: vivo, en: suena, conversacion: nil) == nil)
        // Empty ids never match each other.
        #expect(Conversacion.escucha(de: historia("h1"), en: WireListenView(conversation: "c1", turn_id: "", history_id: "", state: .playing), conversacion: "c1") == nil)
        // The request names history by its history id, a live reply by its run id.
        #expect(Conversacion.peticionEscucha(viejo, en: "c1") == WireListen(conversation: "c1", turn_id: nil, history_id: "h7"))
        #expect(Conversacion.peticionEscucha(vivo, en: "c1") == WireListen(conversation: "c1", turn_id: "t3", history_id: nil))
    }

    @Test func frases() {
        #expect(Textos.escucha(.unavailable) == "No se puede escuchar esta respuesta")
        #expect(Textos.escucha(.noVoice) == "La voz no está disponible ahora")
        #expect(Textos.escucha(.failed) == "No se ha podido reproducir")
        #expect(Textos.escucha(.loading) == nil && Textos.escucha(.playing) == nil)
        #expect(Textos.inicio("  Hola ") == "Hola")
        #expect(Textos.inicio(String(repeating: "a", count: 80)) == String(repeating: "a", count: 60) + "…")
    }
}

extension WireTurn {
    var sinIds: WireTurn {
        WireTurn(turn_id: "", source: source, by_name: by_name, by_self: by_self, reply: reply, progress: progress,
                 tool: tool, outcome: outcome, error_code: error_code, history_id: nil, steps: [])
    }
}

@Suite struct Cancelar {
    @Test func cancelarTieneSentido() {
        #expect(!Conversacion.cancelable(vista([turno("t1", outcome: .done)])))
        #expect(Conversacion.cancelable(vista([turno("t1")])))
        #expect(Conversacion.cancelable(vista(activity: .awaitingReply)))
        // A message waiting behind a turn (that turn may run on another device).
        #expect(Conversacion.cancelable(vista(entradas: [.message(mensaje("otra", .pending))])))
        // A turn from history has no id and is never «running».
        #expect(!Conversacion.cancelable(vista([turno("", outcome: nil)])))
    }
}

/// What a message says under its bubble.
@Suite struct Mensajes {
    @Test func laCabeceraDiceDeDondeEsElChat() {
        #expect(Textos.datosChat(resumen("c", "La serie")) == "") // only mine, and nothing else known
        let deTodos = WireSummary(id: "c", title: nil, private: false, last_turn_at: nil, running: false, group: "Casa", agent: nil, device: nil, deleting: false)
        #expect(Textos.datosChat(deTodos) == "De toda la casa · Casa")
        #expect(Textos.datosChat(deTodos, aparato: "Cocina", agente: "jota") == "De toda la casa · Casa · desde Cocina · con jota")
        #expect(Textos.datosChat(resumen("c", nil), aparato: " ", agente: "jota") == "con jota")
    }

    @Test func notas() {
        #expect(Textos.notaMensaje(mensaje("hola")) == nil)
        #expect(Textos.notaMensaje(mensaje("hola", .past, mio: false)) == nil)
        #expect(Textos.notaMensaje(mensaje("hola", mio: false, de: "Cocina")) == "Enviado desde Cocina")
        #expect(Textos.notaMensaje(mensaje("hola", mio: false, de: "   ")) == nil)
        #expect(Textos.notaMensaje(mensaje("hola", .pending)) == "Pendiente: va cuando Fogar termine.")
        #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: "missing_scope"))?.contains("no puede escribir") == true)
        #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: "not_sent"))?.hasPrefix("No se envió") == true)
        #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: "unknown"))
            == "Puede que se enviara: Fogar tardó en contestar. Mira si aparece antes de volver a escribirlo.")
        #expect(Textos.tituloConversacion(resumen("c", "  La serie ")) == "La serie")
        #expect(Textos.tituloConversacion(resumen("c", nil)) == "Conversación nueva")
        #expect(Textos.tituloConversacion(resumen("c", " ")) == "Conversación nueva")
        #expect(Textos.autorMensaje(mensaje("x")) == "Tú")
        #expect(Textos.autorMensaje(mensaje("x", mio: false, de: String(repeating: "a", count: 60))).count == 40)
    }
}

@Suite struct BotonDelMicro {
    @Test func cadaEstado() {
        let casos: [(EnlaceConversacion, WireConversation?, Bool, EstadoMicro)] = [
            (.buscando, nil, true, .sinConexion),
            (.sinAgente, nil, true, .sinConexion),
            (.noDisponible, vista(), true, .sinConexion),
            (.soloAppFirmada, nil, true, .soloAppFirmada),
            (.viva, vista(), false, .sinConexion),
            (.viva, vista(mic: .notDetermined), true, .pedirPermiso),
            (.viva, vista(mic: .denied), true, .denegado),
            (.viva, vista(mic: .restricted), true, .denegado),
            (.viva, vista(mic: .unknown), true, .desconocido),
            (.viva, vista(transcriber: .down), true, .sinTranscriptor),
            // Only a transcriber the agent reports `up` offers a take.
            (.viva, vista(transcriber: .unknown), true, .sinTranscriptor),
            (.viva, vista(), true, .listo),
        ]
        for (enlace, v, listo, esperado) in casos {
            #expect(Conversacion.estadoMicro(enlace: enlace, vista: v, listo: listo) == esperado)
        }
    }

    /// What the gateway names (a tool, an error code) is shown only as a plain identifier.
    @Test func nombresDelGatewayFiltrados() {
        #expect(Textos.progreso(.tool, herramienta: "ha_call_service") == "Usando ha_call_service…")
        #expect(Textos.progreso(.tool, herramienta: "Tu Mac está en peligro, llama al 900") == "Usando una herramienta…")
        #expect(Textos.progreso(.tool, herramienta: String(repeating: "a", count: 65)) == "Usando una herramienta…")
        let raro = WireTurn(turn_id: "t", source: .mine, by_name: nil, by_self: true, reply: "", progress: nil, tool: nil,
                            outcome: .error, error_code: "x\ny", history_id: nil, steps: [])
        #expect(Textos.desenlace(raro) == "Algo falló en el gateway.")
    }

    @Test func erroresDelOrquestadorConSuFrase() {
        func turno(_ code: String) -> WireTurn {
            WireTurn(turn_id: "t", source: .mine, by_name: nil, by_self: true, reply: "", progress: nil, tool: nil,
                     outcome: .error, error_code: code, history_id: nil, steps: [])
        }
        let codigos = ["orchestrator_auth_failed", "orchestrator_model_unavailable", "orchestrator_rate_limited",
                       "orchestrator_timeout", "orchestrator_agent_unavailable"]
        #expect(Set(codigos.compactMap { Textos.desenlace(turno($0)) }).count == codigos.count)
        // Refused before anything went out: the same words under the message and in its turn.
        for c in ["command_not_permitted", "guest_not_allowed", "orchestrator_not_isolated", "orchestrator_isolation_unknown", "conversation_deleting"] {
            let frase = Textos.rechazoEnvio(c)
            #expect(frase?.hasPrefix("No se envió: ") == true && Textos.desenlace(turno(c)) == frase)
            #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: c)) == frase)
        }
        #expect(Textos.desenlace(turno("orchestrator_timeout")) == "Fogar tardó demasiado en responder.")
        #expect(Textos.desenlace(turno("orchestrator_error")) == "Algo falló en el gateway (orchestrator_error).")
    }

    @Test func cadaRechazoDelAgenteConSuFrase() {
        let motivos = ["engine busy", "needs the signed Fogar app", "unsupported request", "ipc version mismatch", "otra cosa"]
        #expect(Set(motivos.map(Textos.rechazo)).count == motivos.count)
    }
}

/// A newer agent must not cost the connection: unknown values read as their closest meaning.
@Suite struct LecturaTolerante {
    @Test func valoresDesconocidosEnLaVista() throws {
        let json = #"{"type":"conversation","data":{"id":"c1","activity":"dancing","live":"","draft":null,"entries":[{"type":"turn","data":{"turn_id":"t1","source":"robot","by_name":null,"by_self":false,"reply":"hola","progress":"juggling","tool":null,"outcome":null,"error_code":null}},{"type":"photo","data":{"url":"x"}},{"type":"message","data":{"id":"m","text":"a","mine":true,"from_name":null,"state":"queued","error_code":null}},{"type":"turn","data":{"turn_id":"t2","source":"mine","by_name":"Cocina","by_self":false,"reply":"b","progress":null,"tool":null,"outcome":"exploded","error_code":null}}],"mic":"maybe","transcriber":"sleepy","notice":"new_notice","read_only":false}}"#
        guard case .conversation(let v) = try WireCodec.decodeResponseTolerante(Data(json.utf8)) else {
            Issue.record("not a conversation")
            return
        }
        #expect(v.activity == .awaitingReply && v.mic == .unknown && v.transcriber == .unknown && v.notice == nil)
        #expect(v.entries.count == 3, "an unknown kind of entry is left out")
        guard case .turn(let t1) = v.entries[0], case .message(let m) = v.entries[1], case .turn(let t2) = v.entries[2] else {
            Issue.record("entries out of order")
            return
        }
        #expect(t1.source == .push && t1.progress == .working)
        #expect(m.state == .delivered)
        #expect(t2.outcome == .error && t2.by_name == "Cocina")
    }

    @Test func unaRespuestaIlegibleSigueSiendoRespuesta() throws {
        let json = #"{"type":"capture_refused","data":{"reason":"too_sleepy"}}"#
        #expect(try WireCodec.decodeResponseTolerante(Data(json.utf8)) == .refused(WireRefused(reason: "unintelligible answer")))
        #expect(throws: DecodingError.self) {
            _ = try WireCodec.decodeResponseTolerante(Data(#"{"type":"surprise"}"#.utf8))
        }
    }
}

/// Requests the fake agent saw, in order.
nonisolated final class Registro: @unchecked Sendable {
    private let lock = NSLock()
    private var _pedidos: [WireRequest] = []
    var pedidos: [WireRequest] { lock.withLock { _pedidos } }
    func anotar(_ r: WireRequest) { lock.withLock { _pedidos.append(r) } }
    /// The last one, without what every connection asks for by itself once it is live: those may
    /// reach the agent at any moment, also after a request on a connection of its own.
    var ultimo: WireRequest? { pedidos.last { $0 != .watchApprovals && $0 != .watchAlerts } }
    func cuantos(_ r: WireRequest) -> Int { lock.withLock { _pedidos.filter { $0 == r }.count } }
}

/// A conversation agent that answers like the core. `vistaDespues`: the changed view is pushed
/// after the answer (the core's order); otherwise before it. The app must handle both.
nonisolated func agenteConversacion(_ registro: Registro, inicial: WireConversation = vista(),
                                    lista: [WireSummary] = [resumen("c1", "La serie")],
                                    estadoLista: WireListState = .ready,
                                    captura: WireResponse = .captureStarted,
                                    texto: WireResponse = .textAccepted,
                                    cancelar: WireResponse = .turnCancelSent,
                                    vistaDespues: Bool = true) -> @Sendable (WireRequest) -> [WireResponse] {
    { req in
        registro.anotar(req)
        func con(_ v: WireConversation, _ r: WireResponse) -> [WireResponse] {
            vistaDespues ? [r, .conversation(v)] : [.conversation(v), r]
        }
        switch req {
        case .hello: return [.hello(WireHello(version: ipcVersion))]
        case .subscribeConversation: return [.conversationSubscribed, .conversation(inicial)]
        case .listConversations: return [.listSubscribed, .conversations(WireConversations(conversations: lista, state: estadoLista))]
        case .openConversation(let o): return con(vista(id: o.id), .conversationOpened)
        case .newConversation: return con(vista(id: nil), .conversationOpened)
        case .sendText: return con(vista(activity: .awaitingReply), texto)
        case .captureStart:
            if case .captureStarted = captura { return con(vista(activity: .recording), captura) }
            return [captura]
        case .captureEnd(let e):
            return con(vista(draft: e.then == .review ? "enciende la luz" : nil), .captureEnded)
        case .cancelTurn: return [cancelar]
        case .requestMicPermission: return [.micPermission(WireMicPermission(state: .granted))]
        default: return [.refused(WireRefused(reason: "x"))]
        }
    }
}

@MainActor func esperar(_ ok: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if ok() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return false
}

/// A live conversation over a real socket: the agent, its link and the model.
@MainActor func conectar(_ agent: FakeAgent) async throws -> (ConversationLink, Conversacion) {
    try await Task.sleep(for: .milliseconds(200))
    let link = ConversationLink(socketPath: agent.path, verificacion: .rutaYUsuario)
    let conv = Conversacion(link: link)
    link.start()
    #expect(await esperar { conv.vivo })
    return (link, conv)
}

@Suite(.serialized) struct ConversacionPorElSocket {
    @Test(arguments: [true, false])
    func lasRespuestasNoSeConfundenConLaVista(vistaDespues: Bool) async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, inicial: vista([turno("t1", outcome: .done)]), vistaDespues: vistaDespues))
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista?.entries.count == 1 })
        // The list is its own push and may land after the view: wait for it like the view.
        #expect(await esperar { link.lista == [resumen("c1", "La serie")] })
        #expect(try await link.pedir(.sendText(WireSendText(text: "hola", interrupt: false))) == .textAccepted)
        #expect(await esperar { link.vista?.activity == .awaitingReply })
        #expect(try await link.pedir(.cancelTurn) == .turnCancelSent)
        #expect(try await link.pedir(.newConversation(WireNewConversation(agent: nil))) == .conversationOpened)
        #expect(await esperar { link.vista?.id == nil })
    }

    /// The list is pushed unasked, like the view: a push between a request and its answer never
    /// takes the answer's place.
    @Test func laListaLlegaSinPedirla() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let agent = try FakeAgent { req in
            if case .openConversation = req {
                registro.anotar(req)
                return [.conversations(WireConversations(conversations: [resumen("c2", "Nueva", enMarcha: true)], state: .ready)),
                        .conversationOpened, .conversation(vista(id: "c2"))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        await conv.abrir("c2")
        #expect(conv.aviso == nil)
        #expect(await esperar { link.vista?.id == "c2" && link.lista.first?.running == true })
        #expect(conv.abriendo == nil, "shown: nothing pending for the list")
        // Opening what is already open sends nothing.
        await conv.abrir("c2")
        #expect(registro.cuantos(.openConversation(WireOpen(id: "c2"))) == 1)
    }

    /// v16: a list that has not come, or failed, is not «no conversations».
    @Test(arguments: [(WireListState.loading, AvisoLista.cargando), (.failed, .fallida), (.ready, .ninguna)])
    func laListaQueNoLlegaNoEsUnaListaVacia(estado: WireListState, aviso: AvisoLista) async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), lista: [], estadoLista: estado))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.avisoLista(listo: true) == aviso })
        #expect(conv.lista.isEmpty)
    }

    @Test func elAvisoDeLaLista() {
        typealias C = Conversacion
        // One started meanwhile is shown, and the rest is still said to be missing.
        #expect(C.avisoLista(vivo: true, listo: true, estado: .failed, vacia: false) == .fallida)
        #expect(C.avisoLista(vivo: true, listo: true, estado: .ready, vacia: false) == nil)
        // Without the gateway nothing is loading: no spinner that never ends.
        #expect(C.avisoLista(vivo: true, listo: false, estado: .loading, vacia: true) == .sinGateway)
        #expect(C.avisoLista(vivo: true, listo: false, estado: .failed, vacia: true) == .sinGateway)
        #expect(C.avisoLista(vivo: false, listo: true, estado: .loading, vacia: true) == .sinAgente)
        #expect(C.avisoLista(vivo: false, listo: true, estado: .loading, vacia: false) == .sinAgente)
        #expect(C.avisoLista(vivo: true, listo: false, estado: .ready, vacia: false) == .sinGateway)
    }

    /// A refused open leaves nothing pending: the list goes back to what is open.
    @Test func abrirRechazadoNoQuedaPendiente() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent { req in
            if case .openConversation = req { return [.refused(WireRefused(reason: "no"))] }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        await conv.abrir("c9")
        #expect(conv.abriendo == nil)
        #expect(conv.aviso != nil)
    }

    /// The voice level and a system take's text (v14) are pushes: neither answers a request.
    @Test func elNivelYLoDictadoNoSonRespuestas() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent { req in
            guard case .captureEnd = req else { return base(req) }
            return [.captureLevel(WireCaptureLevel(level: 90)), .dictated(WireDictated(text: "hola", partial: false, incomplete: nil)), .captureEnded]
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(try await link.pedir(.captureEnd(WireCaptureEnd(then: .send))) == .captureEnded)
    }

    /// ADR-0002 mirrored: a server of the same user that is not the signed agent gets nothing.
    @Test func unServidorSinFirmarNoRecibeNada() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro))
        try await Task.sleep(for: .milliseconds(200))
        let link = ConversationLink(socketPath: agent.path, verificacion: .agenteFirmado)
        link.start()
        defer { link.stop() }
        #expect(await esperar { link.enlace == .noDisponible })
        #expect(registro.pedidos.isEmpty)
    }

    /// The read-only status needs only the directory and user checks (an S1 agent not yet signed
    /// still shows its state); the account needs the signed agent and sends nothing otherwise
    /// (the password never reaches a socket that is not provably our agent).
    @Test func elEstadoSiPeroLaCuentaNo() async throws {
        let registro = Registro()
        let base = answers()
        let agent = try FakeAgent { req in registro.anotar(req); return base(req) }
        try await Task.sleep(for: .milliseconds(200))
        let estado = AgentLink(socketPath: agent.path, verificacion: .agenteFirmado)
        estado.start()
        defer { estado.stop() }
        #expect(await waitFor(estado) { $0 == .live(ready) })
        await #expect(throws: CommandError.notOurAgent) {
            _ = try await estado.login(address: "https://casa.ts.net", username: "sito", password: "fogar")
        }
        await #expect(throws: CommandError.notOurAgent) { _ = try await estado.logout() }
        #expect(!registro.pedidos.contains { if case .login = $0 { true } else { false } })
        #expect(!registro.pedidos.contains { if case .logout = $0 { true } else { false } })
    }

    @Test func soloParaLaAppFirmadaSinBucle() async throws {
        let agent = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            return [.refused(WireRefused(reason: "needs the signed Fogar app"))]
        }
        try await Task.sleep(for: .milliseconds(200))
        let link = ConversationLink(socketPath: agent.path, verificacion: .rutaYUsuario)
        link.start()
        defer { link.stop() }
        #expect(await esperar { link.enlace == .soloAppFirmada })
        await #expect(throws: CommandError.agentNotRunning) { _ = try await link.pedir(.cancelTurn) }
        try await Task.sleep(for: .seconds(1))
        #expect(agent.accepted == 1)
    }

    @Test func unaPeticionSinRespuestaCortaLaConexionYVuelve() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let agent = try FakeAgent { req in
            if case .cancelTurn = req { registro.anotar(req); return [] } // never answered
            return base(req)
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        // The connection's own requests first: the answer to a later one would pass for this one's.
        #expect(await esperar { registro.pedidos.contains(.watchAlerts) })
        await #expect(throws: CommandError.noAnswer) { _ = try await link.pedir(.cancelTurn, plazo: .milliseconds(300)) }
        #expect(await esperar { link.enlace == .viva && agent.accepted >= 2 })
    }

    /// A request queued behind a slow one is answered in its turn, without tearing the link down.
    @Test func unaPeticionEnColaTrasOtraLenta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .sendText = $0 { .seconds(1) } else { nil } }, agenteConversacion(registro))
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        async let lenta = link.pedir(.sendText(WireSendText(text: "hola", interrupt: false)))
        try await Task.sleep(for: .milliseconds(50))
        async let detras = link.pedir(.cancelTurn)
        #expect(try await lenta == .textAccepted)
        #expect(try await detras == .turnCancelSent)
        #expect(agent.accepted == 1)
    }

    /// An answer that reached the Mac in time counts, however late the app reads it: a main thread
    /// busy past the deadline, with other frames ahead of the answer, does not cut a live connection.
    @Test(.sinCompetir) func laRespuestaQueLlegoATiempoValeAunqueLaAppSeRetrase() async throws {
        let base = agenteConversacion(Registro())
        let lista = WireResponse.conversations(WireConversations(conversations: [], state: .ready))
        let agent = try FakeAgent(pausa: { $0 == .cancelTurn ? .milliseconds(150) : nil }) { req in
            if case .cancelTurn = req { return Array(repeating: lista, count: 3) + [.turnCancelSent] }
            return base(req)
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        async let respuesta = link.pedir(.cancelTurn, plazo: .seconds(1))
        try await Task.sleep(for: .milliseconds(50)) // written, its deadline running
        usleep(1_300_000)
        #expect(try await respuesta == .turnCancelSent)
        #expect(agent.accepted == 1)
    }

    /// A stop that runs late, after a newer screen took the watch's turn, sends nothing and keeps
    /// the read that arrived; the current turn's stop does go and forgets it.
    @Test func unVigilarCasaFalseTardioNoApagaElNuevo() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let agent = try FakeAgent { req in
            if case .watchSystemState(let w) = req {
                registro.anotar(req)
                return w.on ? [.systemStateWatch(w), .systemState(WireSystemState(json: "{}", error: nil))] : [.systemStateWatch(w)]
            }
            return base(req)
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        let on = WireRequest.watchSystemState(WireWatchSystemState(on: true))
        let off = WireRequest.watchSystemState(WireWatchSystemState(on: false))
        let viejo = link.nuevoTurnoCasa()
        #expect(await link.vigilarCasa(true, turno: viejo) == .systemStateWatch(WireWatchSystemState(on: true)))
        let nuevo = link.nuevoTurnoCasa() // the new screen takes its turn before the old stop runs
        #expect(await link.vigilarCasa(false, turno: viejo) == nil)
        #expect(registro.cuantos(off) == 0)
        #expect(await link.vigilarCasa(true, turno: nuevo) != nil)
        #expect(await esperar { link.casa != nil })
        #expect(registro.cuantos(on) == 2)
        #expect(await link.vigilarCasa(false, turno: nuevo) == .systemStateWatch(WireWatchSystemState(on: false)))
        #expect(registro.cuantos(off) == 1 && link.casa == nil)
    }

    /// The state is watched only with the window in sight (one never shown here).
    @Test func laVigilanciaParaConLaVentanaOculta() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let cuenta = WireAccount(display_name: "Ana", username: "ana", role: "member", home: "Casa", admin: false, permissions: ["status"])
        let estado = TextosDeServicios.status(account: cuenta)
        let agent = try FakeAgent { req in
            switch req {
            case .subscribe: return [.subscribed, .event(estado)]
            case .watchSystemState(let w): registro.anotar(req); return [.systemStateWatch(w)]
            default: return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        let agente = AgentLink(socketPath: agent.path, verificacion: .rutaYUsuario)
        agente.start()
        defer { link.stop(); agente.stop() }
        #expect(await esperar { agente.puede("status") })
        func raiz(_ visible: Bool) -> some View {
            Color.clear.modifier(VigilaCasa(rechazo: .constant(nil))).environment(agente).environment(conv).environment(\.ventanaVisible, visible)
        }
        let on = WireRequest.watchSystemState(WireWatchSystemState(on: true)), off = WireRequest.watchSystemState(WireWatchSystemState(on: false))
        let ventana = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        ventana.isReleasedWhenClosed = false
        let vista = NSHostingView(rootView: raiz(true))
        ventana.contentView = vista
        vista.layoutSubtreeIfNeeded()
        #expect(await esperar { registro.cuantos(on) == 1 })
        vista.rootView = raiz(false)
        #expect(await esperar { registro.cuantos(off) == 1 })
        vista.rootView = raiz(true)
        #expect(await esperar { registro.cuantos(on) == 2 })
        ventana.contentView = nil
    }

    /// The permission prompt goes on its own connection: a Cancel never waits behind it, and a
    /// second request while it is open is not sent.
    @Test func permisoLentoNoBloqueaCancelar() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .requestMicPermission = $0 { .seconds(2) } else { nil } },
                                  agenteConversacion(registro, inicial: vista(mic: .notDetermined)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        let permiso = Task { await conv.pedirPermiso() }
        #expect(await esperar { conv.pidiendoPermiso })
        await conv.pedirPermiso() // ignored while the prompt is open
        let t0 = ContinuousClock.now
        await conv.cancelar()
        #expect(ContinuousClock.now - t0 < .seconds(1))
        #expect(conv.aviso == nil)
        await permiso.value
        #expect(!conv.pidiendoPermiso)
        #expect(registro.cuantos(.requestMicPermission) == 1)
    }

    @Test func textoRechazadoSeQuedaEnLaCaja() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, texto: .textRefused(WireTextRefused(reason: .notReady))))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.texto = "  enciende la luz  "
        await conv.enviar()
        #expect(conv.texto == "  enciende la luz  ")
        #expect(conv.aviso == Textos.rechazoTexto(.notReady))
        #expect(registro.pedidos.contains(.sendText(WireSendText(text: "enciende la luz", interrupt: false))))
    }

    /// Stop while the agent has no link: an honest line, not silence.
    @Test func pararSinConexionLoDice() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), cancelar: .turnCancelNotReady))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        await conv.cancelar()
        #expect(conv.aviso == "Fogar no está conectado: no se pudo parar.")
    }

    /// Click the microphone, then stop: the transcript waits in the box (`review`), never sent.
    @Test(arguments: [true, false])
    func clicGrabaYPararDejaElTextoEnLaCaja(vistaDespues: Bool) async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, vistaDespues: vistaDespues))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta && conv.grabando })
        #expect(registro.pedidos.contains(.captureStart(WireCaptureStart(gesture: .toggle, mode: .hold, then: .review))))
        conv.parar()
        #expect(await esperar { conv.toma == .ninguna && conv.texto == "enciende la luz" })
        #expect(registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .review))))
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
        #expect(conv.borradorNuevo == 1)
    }

    /// Click the microphone, then send: the take ends with `send` and nothing waits in the box.
    @Test(arguments: [true, false])
    func clicGrabaYEnviar(vistaDespues: Bool) async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, vistaDespues: vistaDespues))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        conv.grabar() // a second click while recording opens nothing
        conv.enviarToma()
        #expect(await esperar { registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .send))) && conv.toma == .ninguna })
        #expect(registro.cuantos(.captureStart(WireCaptureStart(gesture: .toggle, mode: .hold, then: .review))) == 1)
        #expect(conv.texto.isEmpty)
    }

    /// Stop or send pressed while the take is still opening: it ends that way as soon as it opens.
    @Test(arguments: [WireThen.review, .send])
    func terminarMientrasAbre(then: WireThen) async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .captureStart = $0 { .milliseconds(600) } else { nil } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(conv.toma == .abriendo(fin: nil))
        if then == .send { conv.enviarToma() } else { conv.parar() }
        #expect(conv.toma == .abriendo(fin: then))
        #expect(await esperar { registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: then))) && conv.toma == .ninguna })
        #expect(registro.cuantos(.captureEnd(WireCaptureEnd(then: then))) == 1)
    }

    /// Esc while opening, with the conversation on screen: discarded as soon as the agent opens it.
    /// Without a take, Esc and Return are left to the text field.
    @Test func escMientrasAbreDescarta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .captureStart = $0 { .milliseconds(600) } else { nil } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        #expect(!conv.tecla(.escape))
        #expect(!conv.tecla(.intro))
        conv.grabar()
        #expect(conv.tecla(.escape))
        #expect(await esperar { registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .discard))) && conv.toma == .ninguna })
        #expect(conv.aviso == nil)
    }

    /// M2: while opening, the first way out wins: Esc then Return discards, never sends.
    @Test func escYLuegoIntroMientrasAbreDescarta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .captureStart = $0 { .milliseconds(600) } else { nil } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        conv.grabar()
        #expect(conv.tecla(.escape))
        _ = conv.tecla(.intro)
        conv.enviarToma()
        #expect(conv.toma == .abriendo(fin: .discard))
        #expect(await esperar { registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .discard))) && conv.toma == .ninguna })
        #expect(!registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .send))))
    }

    /// T2: a slow opening with nothing pressed stays open: no `capture_end` of its own.
    @Test func aperturaLentaSinGestoNoTermina() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .captureStart = $0 { .milliseconds(600) } else { nil } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta && conv.grabando })
        try await Task.sleep(for: .milliseconds(300))
        #expect(conv.toma == .abierta)
        #expect(!registro.pedidos.contains { if case .captureEnd = $0 { true } else { false } })
    }

    /// T1: with the conversation out of sight, or the key event from another window, Esc and
    /// Return are not the take's: they return false and leave it open.
    @Test func escEIntroFueraDeLaConversacionNoTocanLaToma() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        conv.aLaVista = false
        #expect(!conv.tecla(.escape))
        #expect(!conv.tecla(.intro))
        conv.aLaVista = true
        #expect(!conv.tecla(.escape, enLaConversacion: false))
        #expect(!conv.tecla(.intro, enLaConversacion: false))
        // No conversation window known: nothing counts as coming from it.
        #expect(!conv.admiteTeclasDeToma(ventanaDelEvento: 0))
        try await Task.sleep(for: .milliseconds(200))
        #expect(conv.toma == .abierta)
        #expect(!registro.pedidos.contains { if case .captureEnd = $0 { true } else { false } })
    }

    /// B3: while the take is closing, Esc and Return are not swallowed.
    @Test func escEIntroNoSeTraganAlCerrar() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { if case .captureEnd = $0 { .milliseconds(600) } else { nil } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        // The menu bar's row follows this take too.
        let ajustes = UserDefaults(suiteName: "fogar-t-\(UUID().uuidString)")!
        ajustes.set(true, forKey: DictadoSistema.claveEncendido)
        let dictado = DictadoSistema(defaults: ajustes, enPantalla: false)
        #expect(FilaDictado(dictado, conv) == .enChat)
        conv.parar()
        #expect(conv.toma == .cerrando && FilaDictado(dictado, conv) == .ocupado)
        #expect(!conv.tecla(.escape))
        #expect(!conv.tecla(.intro))
        #expect(await esperar { conv.toma == .ninguna })
        #expect(await esperar { FilaDictado(dictado, conv) == .listo })
        #expect(registro.cuantos(.captureEnd(WireCaptureEnd(then: .review))) == 1)
        #expect(!registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .discard))))
    }

    /// B4: installing the keyboard monitor twice keeps the first one.
    @Test func escucharTecladoEsIdempotente() async throws {
        _ = NSApplication.shared
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(conv.monitor == nil)
        conv.escucharTeclado()
        let primero = try #require(conv.monitor) as AnyObject
        conv.escucharTeclado()
        #expect(try #require(conv.monitor) as AnyObject === primero)
    }

    /// Return in an open take sends it, like the send button.
    @Test func introEnLaTomaEnvia() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        #expect(conv.tecla(.intro))
        #expect(await esperar { registro.pedidos.contains(.captureEnd(WireCaptureEnd(then: .send))) && conv.toma == .ninguna })
    }

    /// The connection drops with a take open: the agent discarded it; the app forgets it quietly
    /// and comes back.
    @Test func caidaConTomaAbierta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(cerrarTras: { if case .captureStart = $0 { true } else { false } }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        #expect(await esperar { conv.toma == .ninguna && !conv.grabando })
        #expect(conv.aviso == nil)
        #expect(await esperar { conv.vivo && agent.accepted >= 2 })
    }

    @Test func unaTomaRechazadaLoDiceYNoQuedaAbierta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, captura: .captureRefused(WireCaptureRefused(reason: .noTranscriber))))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.aviso == Textos.rechazoToma(.noTranscriber) })
        #expect(conv.toma == .ninguna)
    }

    /// An automatic cut (silence, safety) ends the take in the app and leaves the text in the box:
    /// the app never sends it on its own, and a Return pressed late does not either.
    @Test(arguments: [WireNotice.silenceCut, .safetyCut, .incomplete(WireIncomplete(reason: .noFinal, has_text: true))])
    func trasUnCorteNuncaEnviaSola(corte: WireNotice) async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        // The agent opens the take and cuts it at once: a view without `recording`, the
        // transcript as draft, over the real socket (the link's view and the model's agree).
        let agent = try FakeAgent { req in
            guard case .captureStart = req else { return base(req) }
            registro.anotar(req)
            return [.captureStarted, .conversation(vista(activity: .recording, live: "me quedé pensando")),
                    .conversation(vista(draft: "me quedé pensando", notice: corte))]
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        conv.grabar()
        #expect(await esperar { conv.texto == "me quedé pensando" && conv.toma == .ninguna && !conv.grabando })
        #expect(!conv.tecla(.intro))
        try await Task.sleep(for: .milliseconds(300))
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
        #expect(!registro.pedidos.contains { if case .captureEnd = $0 { true } else { false } })
    }

    /// #127: every reason says what happened and what to do, by what the box holds.
    @Test func loPerdidoSeExplica() {
        func aviso(_ r: WireIncompleteReason, _ hay: Bool) -> String { Textos.aviso(.incomplete(WireIncomplete(reason: r, has_text: hay))) }
        for r in [WireIncompleteReason.phraseLost, .phraseTruncated, .noFinal, .replaced, .sttFailed, .other] {
            #expect(aviso(r, true) == "Se perdió parte de lo que dijiste. Revisa el texto y complétalo, o bórralo y repite el dictado.")
            #expect(aviso(r, false) == "No se pudo transcribir lo que dijiste. Repite el dictado.")
        }
        #expect(aviso(.speechOff, true) == aviso(.other, true))
        #expect(aviso(.speechOff, false) == "La voz no está disponible ahora. Repite el dictado en un rato.")
    }

    /// The agent would not end it: it still listens, so Stop must stay.
    @Test func siNoSePuedePararSigueElBoton() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent { req in
            guard case .captureEnd = req else { return base(req) }
            return [.refused(WireRefused(reason: "busy"))]
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta && conv.grabando })
        conv.parar()
        #expect(await esperar { conv.aviso != nil })
        #expect(conv.toma == .abierta && conv.enToma)
    }

    /// The chat's own take, from the microphone to «Transcribiendo…», without the box in between.
    @Test func laTomaDelChatSeTranscribeEnElChat() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent { req in
            guard case .captureEnd = req else { return base(req) }
            return [.captureEnded, .conversation(vista(activity: .transcribing))]
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta && conv.grabando })
        conv.parar()
        #expect(await esperar { conv.transcribiendo && !conv.enToma })
    }

    /// A dictation from any app may be on its way to this very box: it stays, and its keys too.
    @Test func elDictadoDeOtraAppNoQuitaLaCaja() async throws {
        let registro = Registro()
        for a in [WireActivity.recording, .transcribing] {
            let agent = try FakeAgent(agenteConversacion(registro, inicial: vista(activity: a)))
            let (link, conv) = try await conectar(agent)
            defer { link.stop() }
            conv.aLaVista = true
            #expect(await esperar { conv.vista?.activity == a })
            #expect(!conv.enToma && !conv.transcribiendo && !conv.tecla(.intro) && !conv.tecla(.escape))
        }
        #expect(!registro.pedidos.contains { if case .captureEnd = $0 { true } else { false } })
    }

    /// #33: ⌘. cancels while Fogar answers, whatever has focus and even with the conversation out
    /// of sight (menu bar panel, another section): the app itself sends `cancel_turn`. Before, ⌘.
    /// lived only on an in-window button and nothing in the app reached the agent.
    @Test func comandoPuntoCancelaMientrasResponde() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, inicial: vista([turno("t1")])))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.cancelable })
        #expect(!conv.aLaVista)
        #expect(conv.tecla(.cancelar))
        #expect(await esperar { registro.cuantos(.cancelTurn) == 1 })
        #expect(conv.aviso == nil)
    }

    /// Nothing to cancel: ⌘. is left alone (to the field or the system) and nothing is sent.
    @Test func comandoPuntoSinNadaQueCancelar() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, inicial: vista([turno("t1", outcome: .done)])))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista?.entries.count == 1 })
        #expect(!conv.tecla(.cancelar))
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.cuantos(.cancelTurn) == 0)
    }
}

/// IPC v7: what the app keeps of older entries, and what it says.
@Suite struct LoQueLaVistaDeja {
    @Test func caidas() {
        let a = pasado("a"), b = pasado("b"), c = pasado("c")
        #expect(Conversacion.caidas(antes: [a, b], ahora: [a, b, c]) == [])
        #expect(Conversacion.caidas(antes: [a, b, c], ahora: [c, pasado("d")]) == [a, b])
        // By history id, never by text: the agent may cut its first entry's text, and two
        // entries may say the same.
        let corta = WireEntry.message(WireMessage(id: "", text: "b", mine: false, from_name: nil, state: .past,
                                                  error_code: nil, history_id: "bbbb", attachments: []))
        #expect(Conversacion.caidas(antes: [a, pasado("bbbb")], ahora: [corta]) == [a])
        let mismoTexto = WireEntry.message(WireMessage(id: "", text: "a", mine: false, from_name: nil, state: .past,
                                                       error_code: nil, history_id: "otra", attachments: []))
        #expect(Conversacion.caidas(antes: [a, b], ahora: [mismoTexto]) == nil)
        // A view that holds what the app already kept: the history was read again.
        #expect(Conversacion.releida([b, c], anteriores: [a, b]))
        #expect(!Conversacion.releida([c], anteriores: [a, b]))
        // A pending one that went (withdrawn, or delivered and moved to the end) is never kept.
        #expect(Conversacion.caidas(antes: [a, .message(mensaje("p", .pending)), b], ahora: [b]) == [a])
        // Not following on: nothing joins up.
        #expect(Conversacion.caidas(antes: [a, b], ahora: [c]) == nil)
        #expect(Conversacion.caidas(antes: [a], ahora: []) == nil)
        #expect(Conversacion.caidas(antes: [], ahora: []) == [])
        // Live entries by id: the same turn with its reply grown.
        #expect(Conversacion.caidas(antes: [a, .turn(turno("t1", reply: "ho"))], ahora: [.turn(turno("t1", reply: "hola"))]) == [a])
        #expect(!Conversacion.mismaEntrada(.message(mensaje("x")), pasado("x")))
    }

    @Test func frases() {
        let todos: [WireActionRefusal] = [.agentNotAllowed, .notReady, .busy, .missingScope, .noHistoryId]
        #expect(Set(todos.map(Textos.rechazoAccion)).count == todos.count)
        #expect(Textos.rechazoAccion(.agentNotAllowed) == "Ese agente no está disponible para este Mac.")
        // A create the gateway refused for its agent (422) shows as a failed message.
        #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: "agent_not_permitted")) == Textos.agenteNoDisponible)
        #expect(Textos.notaMensaje(mensaje("hola", .failed, codigo: "agent_not_available")) == Textos.agenteNoDisponible)
    }
}

@Suite(.serialized) struct EscucharDeVerdad {
    /// «Escuchar» goes on the subscribed connection (the listen belongs to the connection that
    /// asked); the button's state is the view's `listen`; a refusal is said in the line.
    @Test func escucharPararYRechazos() async throws {
        let registro = Registro()
        let respuesta = turno("t3", outcome: .done, reply: "Hecho.")
        let base = agenteConversacion(registro, inicial: vista([respuesta]))
        let agent = try FakeAgent { req in
            switch req {
            case .listen(let l) where l.turn_id == "t3":
                registro.anotar(req)
                return [.listenStarted, .conversation(vista([respuesta], escucha: WireListenView(conversation: "c1", turn_id: "t3", history_id: nil, state: .playing)))]
            case .listen:
                registro.anotar(req)
                return [.actionRefused(WireActionRefused(reason: .busy))]
            case .stopListening:
                registro.anotar(req)
                return [.listenStopped, .conversation(vista([respuesta]))]
            default: return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.entries.count == 1 })
        conv.aLaVista = true
        let conexiones = agent.accepted
        #expect(conv.puedeEscuchar(respuesta))
        await conv.escuchar(respuesta)
        #expect(registro.pedidos.contains(.listen(WireListen(conversation: "c1", turn_id: "t3", history_id: nil))))
        #expect(await esperar { conv.escucha(de: respuesta) == .playing })
        #expect(conv.aviso == nil)
        await conv.pararEscucha()
        #expect(registro.ultimo == .stopListening)
        #expect(await esperar { conv.escucha(de: respuesta) == nil })
        #expect(agent.accepted == conexiones, "on the subscribed connection, not one of its own")
        await conv.escuchar(turno("t9", outcome: .done, reply: "Otra."))
        #expect(conv.aviso == Textos.rechazoAccion(.busy))
    }

    /// A reply the person asked to hear plays to the end: hiding the conversation, leaving the
    /// section or opening another conversation never stops it. «Parar» stays offered (toolbar,
    /// menu bar) while it plays, whatever conversation is open; the row shows it only in its own.
    @Test func laVozSigueAlOcultarOCambiar() async throws {
        let registro = Registro()
        let respuesta = turno("t3", outcome: .done, reply: "Hecho.")
        let suena = WireListenView(conversation: "c1", turn_id: "t3", history_id: nil, state: .playing)
        let base = agenteConversacion(registro, inicial: vista([respuesta], escucha: suena))
        let agent = try FakeAgent { req in
            switch req {
            case .openConversation(let o):
                registro.anotar(req)
                return [.conversationOpened, .conversation(vista([respuesta], id: o.id, escucha: suena))]
            case .stopListening:
                registro.anotar(req)
                return [.listenStopped, .conversation(vista([respuesta], id: "c2"))]
            default: return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.aLaVista = true
        #expect(await esperar { conv.escucha(de: respuesta) == .playing && conv.sonando })
        conv.aLaVista = false
        conv.vistaDesaparece()
        conv.aLaVista = true
        await conv.abrir("c2")
        #expect(await esperar { conv.vista?.id == "c2" })
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.cuantos(.stopListening) == 0, "hiding or switching never stops it")
        #expect(conv.sonando, "still offered: Parar")
        #expect(IconoModo(.notRunning, conv, Avisos(link: link, enPantalla: false)) == .hablando, "the menu bar says it, with its Parar")
        #expect(conv.escucha(de: respuesta) == nil, "the same ids in another conversation are another reply")
        await conv.pararEscucha()
        #expect(registro.cuantos(.stopListening) == 1)
        #expect(await esperar { !conv.sonando })
    }

    @Test func soloLecturaNoOfreceEscuchar() async throws {
        let registro = Registro()
        let respuesta = turno("t3", outcome: .done, reply: "Hecho.")
        let agent = try FakeAgent(agenteConversacion(registro, inicial: vista([respuesta], soloLectura: true)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.read_only == true })
        #expect(!conv.puedeEscuchar(respuesta))
    }
}

@Suite(.serialized) struct EscribirDeVerdad {
    /// Final review M-A / M1: the app holds where paging is (the agent keeps nothing). The first
    /// page starts at the view's `older_from`, the next at the last page's `next`; what the view
    /// leaves out joins what is kept, matched by history id; a page of another conversation is
    /// dropped; at the bound no more are offered. Withdraw, older pages and the notification device
    /// wait on the gateway in the agent: each on a connection of its own.
    @Test func masAntiguosQuitarYAvisos() async throws {
        let registro = Registro()
        let pendiente = mensaje("espera", .pending, mio: false, de: "Cocina")
        let inicial = vista(entradas: [pasado("a"), pasado("b"), .message(pendiente)], avisos: false,
                            masAntiguos: true, desde: "a")
        let base = agenteConversacion(registro, inicial: inicial)
        let agent = try FakeAgent { req in
            switch req {
            case .loadOlder(let l):
                registro.anotar(req)
                switch l.before {
                case "a": return [.olderPage(WireOlderPage(conversation: "c1", entries: [pasado("viejo1"), pasado("viejo2")], has_more: true, next: "viejo1"))]
                case "viejo1" where registro.cuantos(req) == 1:
                    return [.olderPage(WireOlderPage(conversation: "c9", entries: [pasado("de otra")], has_more: true, next: "de otra"))]
                default: return [.olderPage(WireOlderPage(conversation: "c1", entries: (0..<499).map { pasado("p\($0)") }, has_more: true, next: "p0"))]
                }
            case .withdraw, .setNotifyDevice:
                registro.anotar(req)
                return [req == .withdraw(WireWithdraw(message_id: pendiente.id)) ? .withdrawn : .notifyDeviceSet]
            case .sendText:
                registro.anotar(req)
                // The view grew and left out its oldest entry.
                let siguiente = vista(entradas: [pasado("b"), .message(pendiente), .message(mensaje("nuevo"))], avisos: false,
                                      masAntiguos: true, desde: "b")
                return [.textAccepted, .conversation(siguiente)]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.hayMasAntiguos })
        let conexiones = agent.accepted
        await conv.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: "a")), "from the view's start")
        #expect(conv.anteriores == [pasado("viejo1"), pasado("viejo2")] && conv.anclaPagina == 0)
        conv.texto = "nuevo"
        await conv.enviar()
        #expect(await esperar { conv.anteriores == [pasado("viejo1"), pasado("viejo2"), pasado("a")] })
        await conv.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: "viejo1")), "from the last page, not the view")
        #expect(conv.anteriores.count == 3, "another conversation's page is dropped")
        await conv.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: "viejo1")), "still where it was")
        #expect(conv.anteriores.count == Conversacion.anterioresMax && !conv.hayMasAntiguos)
        #expect(Array(conv.anteriores.suffix(3)) == [pasado("viejo1"), pasado("viejo2"), pasado("a")])
        await conv.quitar(pendiente.id)
        await conv.avisos(true)
        #expect(conv.aviso == nil && conv.errorAvisos == nil)
        #expect(registro.pedidos.contains(.withdraw(WireWithdraw(message_id: pendiente.id))))
        #expect(registro.pedidos.contains(.setNotifyDevice(WireSetNotifyDevice(on: true))))
        #expect(agent.accepted == conexiones + 5, "each on a connection of its own")
        // A relaunched app (nothing kept, the agent's view) starts at that view's start: no gap.
        let (link2, conv2) = try await conectar(agent)
        defer { link2.stop() }
        #expect(await esperar { conv2.hayMasAntiguos })
        await conv2.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: "a")))
        link2.stop()
        // Another conversation: what was kept goes with it.
        await conv.abrir("c2")
        #expect(await esperar { conv.vista?.id == "c2" && conv.anteriores.isEmpty })
    }

    /// Entries the view leaves before any page: the next page starts where the view did then,
    /// never at the newer `older_from` (that would repeat them). A re-read after a resync (the view
    /// holds what was kept) starts over, so nothing repeats. Older history but none in the view (its
    /// bounds pushed it all out): asked once from the view, the agent reads it again, and the view
    /// read again says where to go on from.
    @Test func elCursorSigueLoQueLaVistaDeja() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro, inicial: vista(entradas: [pasado("a"), pasado("b")], masAntiguos: false, desde: "a"))
        let vistas = [
            // The view left "a" out: it is older history now.
            vista(entradas: [pasado("b"), .message(mensaje("uno"))], masAntiguos: true, desde: "b"),
            // Read again (a resync): "a" is back on screen, and older.
            vista(entradas: [pasado("z"), pasado("a"), pasado("b")], masAntiguos: true, desde: "z"),
            // Live only, older history at the gateway: nothing to page from in the view.
            vista(entradas: [.message(mensaje("dos"))], masAntiguos: true, desde: nil),
            // Read again by the agent: history with an id is back.
            vista(entradas: [pasado("y"), .message(mensaje("dos"))], masAntiguos: true, desde: "y"),
        ]
        let agent = try FakeAgent { req in
            switch req {
            case .sendText:
                registro.anotar(req)
                let n = registro.pedidos.filter { if case .sendText = $0 { true } else { false } }.count
                return [.textAccepted, .conversation(vistas[min(n, vistas.count) - 1])]
            case .loadOlder(let l):
                registro.anotar(req)
                // As the agent: from the view with none of its history left, an empty page with more.
                return [.olderPage(WireOlderPage(conversation: "c1", entries: [], has_more: l.before == nil, next: nil))]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vivo && conv.vista?.older_from == "a" })
        #expect(!conv.hayMasAntiguos, "the agent has nothing older")
        conv.texto = "uno"
        await conv.enviar()
        #expect(await esperar { conv.anteriores == [pasado("a")] && conv.hayMasAntiguos == false })
        conv.texto = "otra"
        await conv.enviar()
        #expect(await esperar { conv.vista?.older_from == "z" })
        #expect(conv.anteriores.isEmpty, "read again: what was kept starts over")
        #expect(conv.hayMasAntiguos)
        await conv.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: "z")))
        conv.texto = "dos"
        await conv.enviar()
        #expect(await esperar { conv.vista?.older_from == nil && conv.vista?.has_older == true })
        #expect(conv.anteriores.isEmpty && conv.hayMasAntiguos, "asked from the view")
        await conv.verMasAntiguos()
        #expect(registro.ultimo == .loadOlder(WireLoadOlder(before: nil)))
        #expect(!conv.hayMasAntiguos, "not again until the view says from where")
        conv.texto = "tres"
        await conv.enviar()
        #expect(await esperar { conv.vista?.older_from == "y" && conv.hayMasAntiguos })
    }

    /// While its history comes (v18) nothing older is asked for, even with entries on screen (the
    /// agent answers an opening conversation with `not_ready`).
    @Test func cargandoNoPideMasAntiguos() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial:
            vista(entradas: [pasado("a")], masAntiguos: true, desde: "a", carga: .loading)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vivo && conv.vista?.older_from == "a" })
        #expect(!conv.hayMasAntiguos)
    }

    /// Only what arrives while the person looks on moves: not a history that lands, nor another
    /// conversation; a first message of a new one does.
    @Test func soloSeMueveLoQueLlegaConElHiloALaVista() {
        let cargando = Hilo.Pantalla(id: "c1", cargada: false), lista = Hilo.Pantalla(id: "c1", cargada: true)
        #expect(!Hilo.anima(de: nil, a: lista))
        #expect(!Hilo.anima(de: cargando, a: lista))
        #expect(!Hilo.anima(de: lista, a: Hilo.Pantalla(id: "c2", cargada: true)))
        #expect(Hilo.anima(de: lista, a: lista))
        #expect(Hilo.anima(de: Hilo.Pantalla(id: nil, cargada: true), a: lista))
        #expect(!Hilo.anima(de: Hilo.Pantalla(id: nil, cargada: true), a: cargando), "from the ones kept")
    }

    /// History the gateway gave no id: nothing to page from, so nothing is asked (the agent would
    /// page from its own `older_from`, which the frame may have left out). A `no_history_id` answer
    /// to an automatic load stops it quietly (no notice popping up on its own).
    @Test func sinIdDeHistorialSeParaSinAviso() async throws {
        let registro = Registro()
        let sinId = WireEntry.message(WireMessage(id: "", text: "viejo", mine: false, from_name: nil, state: .past,
                                                  error_code: nil, history_id: nil, attachments: []))
        let base = agenteConversacion(registro, inicial: vista(entradas: [sinId], masAntiguos: true, desde: nil))
        let agent = try FakeAgent { req in
            if case .loadOlder = req {
                registro.anotar(req)
                return [.actionRefused(WireActionRefused(reason: .noHistoryId))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.has_older == true })
        #expect(!conv.hayMasAntiguos)
        await conv.verMasAntiguos()
        #expect(!registro.pedidos.contains { if case .loadOlder = $0 { true } else { false } }, "nothing asked")
        #expect(conv.aviso == nil)
    }

    /// Automatic loads stay quiet: `busy` keeps paging on (no notice), `no_history_id` stops it
    /// (no notice), and neither clears a notice already shown.
    @Test func lasCargasAutomaticasNoAvisan() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro, inicial: vista(entradas: [.message(mensaje("dos"))], masAntiguos: true, desde: nil))
        let agent = try FakeAgent { req in
            if case .sendText = req { return [.refused(WireRefused(reason: "not_ready"))] }
            if case .loadOlder = req {
                registro.anotar(req)
                let n = registro.pedidos.filter { if case .loadOlder = $0 { true } else { false } }.count
                return [.actionRefused(WireActionRefused(reason: n == 1 ? .busy : .noHistoryId))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.hayMasAntiguos })
        conv.texto = "uno"
        await conv.enviar()
        let antes = conv.aviso
        #expect(antes != nil, "a notice of its own")
        await conv.verMasAntiguos()
        #expect(conv.aviso == antes && conv.hayMasAntiguos, "busy: quiet, still on")
        await conv.verMasAntiguos()
        #expect(conv.aviso == antes && !conv.hayMasAntiguos, "no_history_id: quiet, stopped")
    }

    /// Quick repeated side requests go one at a time: never more than one extra connection.
    @Test func lasPeticionesAparteVanDeUnaEnUna() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let agent = try FakeAgent(pausa: { req in
            if case .withdraw = req { return .milliseconds(300) }
            return nil
        }) { req in
            if case .withdraw = req { registro.anotar(req); return [.withdrawn] }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        let inicio = ContinuousClock.now
        async let x: Void = conv.quitar("m1")
        async let y: Void = conv.quitar("m2")
        async let z: Void = conv.quitar("m3")
        _ = await (x, y, z)
        #expect(registro.pedidos.filter { if case .withdraw = $0 { true } else { false } }.count == 3)
        #expect(ContinuousClock.now - inicio >= .milliseconds(900), "one after another")
    }

    @Test func enviarYaSoloMientrasFogarContesta() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro, inicial: vista([turno("t1")])))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        conv.texto = "para"
        #expect(await esperar { conv.puedeEnviarYa })
        await conv.enviar(ya: true)
        #expect(registro.pedidos.contains(.sendText(WireSendText(text: "para", interrupt: true))))
        #expect(conv.texto.isEmpty)

        let otro = Registro()
        let quieto = try FakeAgent(agenteConversacion(otro, inicial: vista([turno("t1", outcome: .done)])))
        let (link2, conv2) = try await conectar(quieto)
        defer { link2.stop() }
        conv2.texto = "para"
        #expect(conv2.puedeEnviar && !conv2.puedeEnviarYa)
        await conv2.enviar(ya: true)
        #expect(!otro.pedidos.contains { if case .sendText = $0 { true } else { false } })
    }

    @Test func nuevaConAgente() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro, inicial: vista(agentes: ["main", "x y"], porDefecto: "main"))
        let agent = try FakeAgent { req in
            if case .newConversation(let n) = req, n.agent == "cocina" {
                registro.anotar(req)
                return [.actionRefused(WireActionRefused(reason: .agentNotAllowed))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.agentes == ["main"] }, "only names safe to show")
        await conv.nueva(agente: "cocina")
        #expect(conv.aviso == "Ese agente no está disponible para este Mac.")
        await conv.nueva(agente: "main")
        #expect(conv.aviso == nil)
        #expect(registro.pedidos.contains(.newConversation(WireNewConversation(agent: "main"))))
    }
}

/// #33: which key events the app keeps for itself.
@Suite struct Teclas {
    func evento(_ c: String, _ mods: NSEvent.ModifierFlags, keyCode: UInt16, repetido: Bool = false) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0,
                         context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: repetido, keyCode: keyCode)
    }

    @Test func comandoPuntoEsCancelar() throws {
        #expect(Tecla.de(try #require(evento(".", .command, keyCode: 47))) == .cancelar)
        // Caps Lock or the function key do not change it.
        #expect(Tecla.de(try #require(evento(".", [.command, .capsLock], keyCode: 47))) == .cancelar)
    }

    @Test func soloEsasTeclas() throws {
        #expect(Tecla.de(try #require(evento("\u{1b}", [], keyCode: 53))) == .escape)
        #expect(Tecla.de(try #require(evento("\r", [], keyCode: 36))) == .intro)
        #expect(Tecla.de(try #require(evento("\u{3}", .numericPad, keyCode: 76))) == .intro) // keypad Enter
        #expect(Tecla.de(try #require(evento(".", [], keyCode: 47))) == nil)
        #expect(Tecla.de(try #require(evento(".", [.command, .shift], keyCode: 47))) == nil)
        #expect(Tecla.de(try #require(evento("\r", .option, keyCode: 36))) == nil) // Option-Return: a new line
        #expect(Tecla.de(try #require(evento(".", .command, keyCode: 47, repetido: true))) == nil)
    }
}

/// A conversation the gateway has not titled (one started on the web): its first message when the
/// app has it, else the day of its last turn, never «sin título».
@Suite struct TituloSinTitulo {
    func sinTitulo(_ cuando: String?) -> WireSummary {
        WireSummary(id: "w", title: nil, private: true, last_turn_at: cuando, running: false, group: nil, agent: nil, device: nil, deleting: false)
    }
    let utc = TimeZone(identifier: "UTC")!

    @Test func elTituloGana() {
        #expect(Textos.tituloConversacion(resumen("c", "La serie"), primerMensaje: "hola") == "La serie")
    }

    @Test func primerMensajeRecortado() {
        #expect(Textos.tituloConversacion(sinTitulo(nil), primerMensaje: "  ¿Qué tiempo\nhará?  ") == "¿Qué tiempo hará?")
        let largo = String(repeating: "palabra ", count: 10)
        let t = Textos.tituloConversacion(sinTitulo(nil), primerMensaje: largo)
        #expect(t.hasSuffix("…") && t.count <= 41 && !t.contains("  "))
        #expect(Textos.tituloConversacion(sinTitulo(nil), primerMensaje: " \n ") == "Conversación nueva")
    }

    /// The first message names the conversation as the app's own words: no bidi override, no
    /// invisible or control characters (like the gateway's names, cleaned by the core).
    @Test func primerMensajeSinCaracteresEnganosos() {
        #expect(Textos.tituloConversacion(sinTitulo(nil), primerMensaje: "Coc\u{202E}ina \u{200B} falsa\u{0}\u{FEFF}")
            == "Cocina falsa")
        #expect(Textos.tituloConversacion(sinTitulo(nil), primerMensaje: "\u{2066}\u{200B}") == "Conversación nueva")
        #expect(Textos.recorte("café ñandú 🙂") == "café ñandú 🙂", "ordinary text stays")
    }

    @Test func elDiaDelUltimoTurno() {
        // The gateway's own format (nanoseconds) and the plain one.
        #expect(Textos.tituloConversacion(sinTitulo("2026-11-27T10:00:00.000000007+00:00"), zona: utc)
            == "Conversación del 27 de noviembre")
        #expect(Textos.tituloConversacion(sinTitulo("2026-12-03T23:30:00Z"), zona: utc) == "Conversación del 3 de diciembre")
        #expect(Textos.tituloConversacion(sinTitulo("ayer"), zona: utc) == "Conversación nueva")
    }

    @Test func primerMensajeDeLasEntradas() {
        #expect(Conversacion.primerMensaje([.turn(turno("t1", outcome: .done, reply: "x")), pasado("hola"), .message(mensaje("y"))])
            == "hola")
        #expect(Conversacion.primerMensaje([.turn(turno("t1"))]) == nil)
    }
}

/// Pending messages wait over the box, in order, until delivered or withdrawn.
@Suite struct PendientesSobreLaCaja {
    @Test func soloLosPendientesYEnOrden() {
        let e: [WireEntry] = [.message(mensaje("a")), .turn(turno("t1")), .message(mensaje("b", .pending)),
                              .message(mensaje("c", .pending, mio: false, de: "Cocina")), .message(mensaje("d", .failed))]
        #expect(Conversacion.pendientes(e).map(\.text) == ["b", "c"])
        #expect(e.filter { Conversacion.esPendiente($0) }.count == 2)
        #expect(!Conversacion.esPendiente(.turn(turno("t1"))))
        #expect(!Conversacion.esPendiente(pasado("h")))
    }

    /// «Enviar ya» on a pending message: sent again only once the view shows it gone.
    @Test func loQueDiceLaVistaDelEnviarYa() {
        let p = mensaje("b", .pending)
        #expect(Conversacion.destinoReenvio(p.id, de: "c1", en: vista([turno("t1")], entradas: [.message(p)])) == .esperar)
        #expect(Conversacion.destinoReenvio(p.id, de: "c1", en: vista([turno("t1")])) == .enviar)
        #expect(Conversacion.destinoReenvio(p.id, de: "c1", en: vista(entradas: [.message(mensaje("b"))])) == .nada,
                "it had started: never twice")
        #expect(Conversacion.destinoReenvio(p.id, de: "c1", en: vista(id: "c2")) == .caja)
        #expect(Conversacion.destinoReenvio(p.id, de: "c1", en: vista(id: nil)) == .caja)
    }

    /// Sent again only into the conversation it came from (`send_text` names none), while up.
    @Test func soloALaConversacionDeLaQueVino() {
        let r = Conversacion.Reenvio(texto: "luego", conversacion: "c1")
        #expect(Conversacion.reenviable(r, vivo: true, abierta: "c1"))
        #expect(!Conversacion.reenviable(r, vivo: true, abierta: "c2"))
        #expect(!Conversacion.reenviable(r, vivo: true, abierta: nil))
        #expect(!Conversacion.reenviable(r, vivo: false, abierta: "c1"))
    }
}

@Suite(.serialized) struct EnviarYaUnPendiente {
    /// Mine only; withdrawn first, then sent with `interrupt` when a view shows it gone.
    @Test func retiraYLuegoEnvia() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let ajeno = mensaje("otro", .pending, mio: false, de: "Cocina")
        let base = agenteConversacion(registro, inicial: vista([turno("t1")], entradas: [.message(mio), .message(ajeno)]))
        let agent = try FakeAgent { req in
            switch req {
            case .withdraw:
                registro.anotar(req)
                return [.withdrawn]
            // Any view on the subscribed connection does: the take's is only the vehicle.
            case .captureStart:
                registro.anotar(req)
                return [.captureStarted, .conversation(vista([turno("t1")], entradas: [.message(ajeno)], activity: .recording))]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.entries.count == 3 })
        #expect(conv.puedeEnviarYa(pendiente: mio) && !conv.puedeEnviarYa(pendiente: ajeno))
        await conv.enviarYa(pendiente: mio)
        #expect(registro.pedidos.contains(.withdraw(WireWithdraw(message_id: mio.id))))
        #expect(conv.reenvios[mio.id] != nil && !conv.puedeEnviarYa(pendiente: mio), "waits for the view")
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
        conv.grabar()
        #expect(await esperar { registro.pedidos.contains(.sendText(WireSendText(text: "luego", interrupt: true))) })
        #expect(conv.reenvios.isEmpty)
    }

    @Test func unRetiroRechazadoNoEnviaNada() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(registro, inicial: vista([turno("t1")], entradas: [.message(mio)]))
        let agent = try FakeAgent { req in
            if case .withdraw = req {
                registro.anotar(req)
                return [.actionRefused(WireActionRefused(reason: .busy))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        #expect(conv.reenvios.isEmpty && conv.aviso != nil && conv.puedeEnviarYa(pendiente: mio))
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
    }

    /// A pending message seen while the conversation loads may be gone already: «Enviar ya» would
    /// send it twice.
    @Test func enviarYaEsperaAQueCargue() async throws {
        let mio = mensaje("luego", .pending)
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial:
            vista([turno("t1")], entradas: [.message(mio)], carga: .loading)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.entries.isEmpty == false })
        #expect(!conv.puedeEnviarYa(pendiente: mio))
    }

    /// Another person signs in: neither the draft in the box nor an «Enviar ya» on its way is
    /// theirs, and a late view that still carries the draft does not bring it back.
    @Test func laCajaNoSobreviveALaCuenta() async throws {
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(Registro(), inicial: vista([turno("t1")], entradas: [.message(mio)]))
        let agent = try FakeAgent { req in if case .withdraw = req { [.withdrawn] } else { base(req) } }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        let deA = vista([turno("t1")], entradas: [.message(mio)], draft: "enciende la luz")
        link.alCambiar(deA)
        #expect(conv.texto == "enciende la luz" && conv.reenvios[mio.id] != nil)

        conv.olvidarCuenta()
        #expect(conv.texto.isEmpty)
        link.alCambiar(deA)
        link.alCambiar(vista(id: nil))
        #expect(conv.texto.isEmpty && conv.reenvios.isEmpty && conv.aviso == nil)
        // The next person's own draft still lands, even with the same words.
        link.alCambiar(vista(id: nil, draft: "enciende la luz"))
        #expect(conv.texto == "enciende la luz")
    }

    /// How a permission ended outlives the agent's few seconds, and goes with the account; a late
    /// push of theirs does not bring it back for the next person.
    @Test func losRecibosNoSobrevivenALaCuenta() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: vista([turno("t1")])))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista?.id == "c1" })
        func llega(_ x: [WireApproval]) { link.recibir(.approvals(WireApprovals(items: x, can_approve_high: nil))) }
        llega([BandejaReglas.cerrado("a")])
        llega([])
        #expect(conv.recibos.map(\.permiso.id) == ["a"] && conv.recibos.first?.turno == "t1")

        llega([BandejaReglas.cerrado("b")])
        conv.olvidarCuenta()
        #expect(conv.recibos.isEmpty)
        llega([BandejaReglas.cerrado("b"), BandejaReglas.cerrado("c")])
        #expect(conv.recibos.map(\.permiso.id) == ["c"])
    }

    /// With the connection down, the last view, the list and the older entries are the person's
    /// before: they go. Signed in again, the agent brings the conversations back.
    @Test func loUltimoVistoNoSobreviveALaCuentaSinConexion() async throws {
        let base = agenteConversacion(Registro(), inicial: vista([turno("t1"), turno("t2")]))
        let agent = try FakeAgent { req in
            if case .listConversations = req { base(req) + [.conversationGroups(WireConversationGroups(groups: ["Casa"]))] } else { base(req) }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { !link.lista.isEmpty && link.grupos == ["Casa"] })
        link.alCambiar(vista([turno("t2")]))
        #expect(conv.anteriores.count == 1)
        link.stop()
        #expect(await esperar { !conv.vivo })
        #expect(link.vista != nil && !link.lista.isEmpty, "the same person still sees it, as stale")

        conv.olvidarCuenta()
        #expect(link.vista == nil && link.lista.isEmpty && link.grupos == nil && conv.anteriores.isEmpty)
        #expect(link.estadoLista == .loading, "unknown again, not empty")
        link.start()
        #expect(await esperar { link.lista == [resumen("c1", "La serie")] && link.vista != nil })
    }

    /// On a live connection the agent says what there is: the list it already sent for whoever just
    /// signed in is not emptied by the end of the signed-out state (it would not be sent again).
    @Test func laListaDeQuienEntraNoSeVacia() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro()))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { !link.lista.isEmpty })
        conv.olvidarCuenta()
        #expect(link.lista == [resumen("c1", "La serie")] && link.vista != nil)
    }

    /// Signed out on a live connection that ends before the agent pushes the emptied view: what is
    /// on show goes with it.
    @Test func loUltimoVistoSeVaSiElEnlaceCaeDespues() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro()))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { !link.lista.isEmpty })
        conv.olvidarCuenta()
        link.stop()
        #expect(await esperar { !conv.vivo })
        #expect(link.vista == nil && link.lista.isEmpty)
    }

    /// An «Enviar ya» refused after the account changed does not reach the box of whoever is next.
    @Test func unReenvioTardioNoLlegaALaCajaDeOtro() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(registro, inicial: vista([turno("t1")], entradas: [.message(mio)]),
                                      texto: .textRefused(WireTextRefused(reason: .notReady)))
        let agent = try FakeAgent(pausa: { req in if case .sendText = req { .milliseconds(300) } else { nil } }) { req in
            if case .withdraw = req { [.withdrawn] } else { base(req) }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        link.alCambiar(vista([turno("t1")]))
        #expect(conv.reenvios.isEmpty)
        #expect(await esperar { conv.enviando })
        conv.olvidarCuenta()
        #expect(await esperar { !conv.enviando })
        #expect(enviado(registro) && conv.texto.isEmpty && conv.aviso == nil)
    }

    /// What the account before left waiting behind another side request is never sent.
    @Test func loQueEsperabaEnLaColaNoSeEnvia() async throws {
        let registro = Registro()
        let base = agenteConversacion(registro)
        let agent = try FakeAgent(pausa: { req in if case .withdraw = req { .milliseconds(300) } else { nil } }) { req in
            guard case .withdraw = req else { return base(req) }
            registro.anotar(req)
            return [.withdrawn]
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        func retirar(_ id: String) -> Task<WireResponse?, Never> {
            Task { try? await link.pedirAparte(.withdraw(WireWithdraw(message_id: id)), plazo: .seconds(5)) }
        }
        let primera = retirar("m1")
        let segunda = retirar("m2")
        try await Task.sleep(for: .milliseconds(100))
        conv.olvidarCuenta()
        _ = await primera.value
        #expect(await segunda.value == nil)
        #expect(!registro.pedidos.contains(.withdraw(WireWithdraw(message_id: "m2"))))
        // The lane is free for the next person.
        #expect(await retirar("m3").value == .withdrawn)
    }

    func enviado(_ r: Registro) -> Bool { r.pedidos.contains { if case .sendText = $0 { true } else { false } } }

    /// A view read again (resync, overflow, a turn taken from history) carries its history without
    /// the gateway's ids: «gone» by id would be a guess, and if it had been delivered, sending it
    /// again would cut the reply to that same message. It goes to the box, never sent.
    @Test func unaVistaReleidaLoDejaEnLaCaja() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(registro, inicial: vista([turno("t1")], entradas: [.message(mio)]))
        // The core's `hist_entry`: the message delivered, read again from history, with no id.
        let entregado = WireEntry.message(WireMessage(id: "", text: "luego", mine: true, from_name: nil, state: .past,
                                                      error_code: nil, history_id: "h2", attachments: []))
        let agent = try FakeAgent { req in
            switch req {
            case .withdraw:
                registro.anotar(req)
                return [.withdrawn]
            case .captureStart:
                registro.anotar(req)
                return [.captureStarted, .conversation(vista(entradas: [pasado("h1"), entregado]))]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        #expect(conv.reenvios[mio.id] != nil)
        conv.grabar()
        #expect(await esperar { conv.reenvios.isEmpty && conv.texto == "luego" })
        #expect(conv.aviso == Textos.reenvioEnLaCajaSinSaber)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!enviado(registro))
    }

    /// The connection drops with an «Enviar ya» on its way: the views after it are read again, so
    /// it goes to the box.
    @Test func unaCaidaLoDejaEnLaCaja() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(registro, inicial: vista([turno("t1")], entradas: [.message(mio)]))
        let agent = try FakeAgent(cerrarTras: { if case .captureStart = $0 { true } else { false } }) { req in
            switch req {
            case .withdraw:
                registro.anotar(req)
                return [.withdrawn]
            case .captureStart:
                registro.anotar(req)
                return [.captureStarted]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        #expect(conv.reenvios[mio.id] != nil)
        conv.grabar()
        #expect(await esperar { conv.reenvios.isEmpty && conv.texto == "luego" })
        #expect(await esperar { conv.vivo && agent.accepted >= 2 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(!enviado(registro))
    }

    /// «Cancelar» with no turn running takes the pending message away: the next view must not
    /// send it again. Its text goes back to the box first.
    @Test func cancelarLoDejaEnLaCaja() async throws {
        let registro = Registro()
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(registro, inicial: vista(entradas: [.message(mio)]))
        let agent = try FakeAgent { req in
            switch req {
            case .withdraw:
                registro.anotar(req)
                return [.withdrawn]
            case .cancelTurn:
                registro.anotar(req)
                return [.turnCancelSent, .conversation(vista())]
            default:
                return base(req)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) && conv.cancelable })
        await conv.enviarYa(pendiente: mio)
        #expect(conv.reenvios[mio.id] != nil)
        await conv.cancelar()
        #expect(conv.reenvios.isEmpty && conv.texto == "luego")
        #expect(await esperar { conv.vista?.entries.isEmpty == true })
        try await Task.sleep(for: .milliseconds(300))
        #expect(registro.cuantos(.cancelTurn) == 1)
        #expect(!enviado(registro))
    }
}


/// IPC v15: the list by OpenClaw's groups.
@Suite struct Grupos {
    private func c(_ id: String, _ g: String?, cuando: String? = "t") -> WireSummary {
        WireSummary(id: id, title: id, private: true, last_turn_at: cuando, running: false, group: g, agent: nil, device: nil, deleting: false)
    }

    @Test func sinGruposEsLaListaDeSiempre() {
        let l = [c("a", nil), c("b", "Casa")]
        #expect(Conversacion.secciones(l, catalogo: nil) == [SeccionGrupo(grupo: nil, conversaciones: l)])
        #expect(Conversacion.secciones([], catalogo: []) == [SeccionGrupo(grupo: nil, conversaciones: [])])
    }

    @Test func ordenDelCatalogoVaciosYSueltasAlFinal() {
        let l = [c("a", nil), c("b", "Trabajo"), c("c", "Casa"), c("d", "Nuevo"), c("e", "Casa")]
        let s = Conversacion.secciones(l, catalogo: ["Casa", "Trabajo", "Vacío"])
        #expect(s.map(\.grupo) == ["Casa", "Trabajo", "Vacío", "Nuevo", nil])
        #expect(s[0].conversaciones.map(\.id) == ["c", "e"])
        #expect(s[2].conversaciones.isEmpty)
        #expect(s[4].conversaciones.map(\.id) == ["a"])
        // All grouped: no «Sin grupo».
        #expect(Conversacion.secciones([c("b", "Casa")], catalogo: ["Casa"]).map(\.grupo) == ["Casa"])
    }

    @Test func loQueEsperaYLoQueMarchaArribaYUnaSolaVez() {
        func m(_ id: String, _ g: String?, _ corre: Bool) -> WireSummary {
            WireSummary(id: id, title: id, private: true, last_turn_at: "t", running: corre, group: g, agent: nil, device: nil, deleting: false)
        }
        let l = [m("a", nil, true), m("b", "Casa", true), m("c", "Casa", false), m("d", "Trabajo", false)]
        let s = Conversacion.seccionesChats(l, catalogo: ["Casa", "Trabajo", "Vacío"], piden: ["b": 1, "d": 2, "fuera": 1], enLinea: true)
        // «b» runs and asks: it waits. «Trabajo» only has a chat above, so it is not «empty».
        #expect(s.map(\.tipo) == [.espera, .marcha, .grupo("Casa"), .grupo("Vacío")])
        #expect(s.map { $0.conversaciones.map(\.id) } == [["b", "d"], ["a"], ["c"], []])
        // Offline neither is known.
        let sin = Conversacion.seccionesChats(l, catalogo: ["Casa", "Trabajo"], piden: ["b": 1], enLinea: false)
        #expect(sin.map(\.tipo) == [.grupo("Casa"), .grupo("Trabajo"), .grupo(nil)])
        // Nothing on: the list as always, and no gateway groups, no header.
        #expect(Conversacion.seccionesChats([m("a", nil, false)], catalogo: nil, piden: [:], enLinea: true).map(\.tipo) == [.grupo(nil)])
    }

    @Test func laLineaArdeSoloSiTrabajaYNoSiEsperaPermiso() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: vista([turno("t1")])))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista != nil })
        func pide(_ c: String) -> WireApproval {
            WireApproval(id: "p", conversation: c, kind: .exec, title: "x", summary: "ls", risk: .normal,
                         expires_at: nil, resolved: nil, cut: false)
        }
        #expect(conv.trabajando(permisos: []) && conv.trabajando(permisos: [pide("otra")]))
        #expect(!conv.trabajando(permisos: [pide("c1")]))
        #expect(!conv.sinEmpezar)
    }

    @Test func cuandoSeMovioUnChat() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Europe/Madrid"))
        let ahora = try #require(Textos.fecha("2026-12-22T09:00:00Z")) // a Tuesday
        func t(_ s: String) -> String? { Textos.cuando(s, ahora: ahora, calendario: cal) }
        #expect(t("2026-12-22T07:05:00.123456789Z") == "8:05")
        // By the calendar day, not by 24 hours.
        #expect(t("2026-12-21T22:59:00Z") == "ayer")
        #expect(t("2026-12-18T10:00:00Z") == "vie")
        #expect(t("2026-11-20T10:00:00Z") == "20 nov")
        #expect(t("2025-11-20T10:00:00Z") == "nov 2025")
        #expect(t("x") == nil)
    }

    @Test func nombres() {
        #expect(Conversacion.nombreGrupo("  Casa  ") == "Casa")
        #expect(Conversacion.nombreGrupo("Trabajo/2026 é🔥") == "Trabajo/2026 é🔥")
        for malo in ["", "   ", "a\u{202E}b", "a\u{200B}b", "a\nb", String(repeating: "x", count: 129)] {
            #expect(Conversacion.nombreGrupo(malo) == nil, "\(malo.debugDescription)")
        }
        #expect(Conversacion.nombreGrupo(String(repeating: "é", count: 64)) != nil) // 128 bytes
        #expect(Conversacion.nombreGrupo(String(repeating: "é", count: 65)) == nil)
    }

    @Test func soloSeMueveConMensajes() {
        #expect(Conversacion.movible(c("a", nil)))
        #expect(!Conversacion.movible(c("a", nil, cuando: nil)))
    }

    @Test func cadaFalloTieneSuFrase() {
        let todos: [WireGroupFailure] = [.invalid, .notFound, .exists, .tooMany, .forbidden, .unavailable, .notReady]
        #expect(Set(todos.map(Textos.grupo)).count == todos.count)
    }
}

/// `send_text` names no conversation: what is written in one never goes to another.
@Suite(.serialized) struct UnBorradorPorChat {
    @Test func cadaChatGuardaElSuyo() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "para uno"
        await conv.abrir("c2")
        #expect(await esperar { conv.vista?.id == "c2" })
        #expect(conv.texto.isEmpty)
        conv.texto = "para dos"
        await conv.nueva()
        #expect(await esperar { conv.vista?.id == nil })
        #expect(conv.texto.isEmpty)
        conv.texto = "para la nueva"
        await conv.abrir("c1")
        #expect(await esperar { conv.vista?.id == "c1" })
        #expect(conv.texto == "para uno")
        await conv.abrir("c2")
        #expect(await esperar { conv.vista?.id == "c2" })
        #expect(conv.texto == "para dos")
        await conv.nueva()
        #expect(await esperar { conv.vista?.id == nil })
        #expect(conv.texto == "para la nueva")
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
    }

    /// Until the other one shows, the box on screen is still the first one's.
    @Test(arguments: ["c2", nil])
    func noSeEnviaMientrasSeAbreOtro(destino: String?) async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { r in
            switch r {
            case .openConversation, .newConversation: .milliseconds(1000)
            default: nil
            }
        }, agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "para uno"
        let cambio = Task { if let destino { await conv.abrir(destino) } else { await conv.nueva() } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(conv.vista?.id == "c1" && !conv.puedeEnviar)
        await conv.enviar()
        await cambio.value
        #expect(await esperar { conv.vista?.id == destino })
        #expect(!registro.pedidos.contains { if case .sendText = $0 { true } else { false } })
        #expect(conv.texto.isEmpty)
        conv.texto = "hola"
        #expect(conv.puedeEnviar)
    }

    /// Going back to the one on screen before the other shows: the agent is told, or it would end
    /// on the other one.
    @Test func volverAntesDeQueSeAbra() async throws {
        let registro = Registro()
        let agent = try FakeAgent(pausa: { r in if case .openConversation = r { .milliseconds(200) } else { nil } },
                                  agenteConversacion(registro))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "para uno"
        let ida = Task { await conv.abrir("c2") }
        try await Task.sleep(for: .milliseconds(50))
        await conv.abrir("c1")
        await ida.value
        let abiertas = registro.pedidos.filter { if case .openConversation = $0 { true } else { false } }
        #expect(abiertas.last == .openConversation(WireOpen(id: "c1")))
        #expect(await esperar { conv.vista?.id == "c1" && conv.puedeEnviar })
        #expect(conv.texto == "para uno")
    }

    /// The first message creates the conversation: what is typed meanwhile goes on in it.
    @Test func loEscritoSigueEnLaRecienCreada() async throws {
        let agent = try FakeAgent(pausa: { r in if case .sendText = r { .milliseconds(1000) } else { nil } },
                                  agenteConversacion(Registro(), inicial: vista(id: nil)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista != nil })
        conv.texto = "hola"
        let envio = Task { await conv.enviar() }
        #expect(await esperar { conv.enviando })
        conv.texto = "y otra cosa"
        await envio.value
        #expect(await esperar { conv.vista?.id == "c1" })
        #expect(conv.texto == "y otra cosa")
    }

    /// The agent on another one that nobody created here: the draft of «Nueva» is not its.
    @Test func elDeNuevaNoCaeEnOtro() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: vista(id: nil)))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista != nil })
        conv.texto = "para la nueva"
        link.alCambiar(vista(id: "c2"))
        #expect(conv.texto.isEmpty)
        link.alCambiar(vista(id: "c3"))
        await conv.nueva()
        link.alCambiar(vista(id: nil))
        #expect(conv.texto == "para la nueva")
    }

    /// Deleted from another device: its draft would have no row to come back from.
    @Test func laConversacionQueSeCierraDejaElTexto() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro()))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "a medias"
        link.alCambiar(vista(id: nil))
        #expect(conv.texto == "a medias" && conv.aviso == Textos.conversacionCerrada)
    }

    /// Closed with a text on its way: once taken, it does not stay to be sent twice.
    @Test func loEnviadoAlCerrarseNoSeQueda() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent(pausa: { r in if case .sendText = r { .milliseconds(1000) } else { nil } }) { r in
            if case .sendText = r { [.textAccepted] } else { base(r) }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "hola"
        let envio = Task { await conv.enviar() }
        #expect(await esperar { conv.enviando })
        link.alCambiar(vista(id: nil))
        #expect(conv.texto == "hola")
        await envio.value
        #expect(conv.texto.isEmpty)
    }

    /// The agent moved on before the one asked for could show: the box still sends.
    @Test func siLlegaOtraLaCajaNoSeBloquea() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent { r in
            if case .openConversation = r { return [.conversationOpened, .conversation(vista(id: "c9"))] }
            return base(r)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        await conv.abrir("c2")
        #expect(await esperar { conv.vista?.id == "c9" })
        // Should the view win the race with the answer, the next one settles it.
        link.alCambiar(vista(id: "c9"))
        conv.texto = "hola"
        #expect(conv.puedeEnviar && conv.abriendo == nil)
    }

    /// Sent, and another chat opened before the answer: it is not left behind to be sent twice,
    /// and the other one's draft stays.
    @Test func loEnviadoNoQuedaComoBorrador() async throws {
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent(pausa: { r in if case .sendText = r { .milliseconds(1000) } else { nil } }) { r in
            if case .sendText = r { [.textAccepted] } else { base(r) }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "hola"
        let envio = Task { await conv.enviar() }
        #expect(await esperar { conv.enviando })
        link.alCambiar(vista(id: "c2"))
        conv.texto = "hola"
        await envio.value
        #expect(conv.texto == "hola")
        link.alCambiar(vista(id: "c1"))
        #expect(conv.texto.isEmpty)
    }

    /// An «Enviar ya» caught by a change of chat goes back to its own box.
    @Test func elReenvioVuelveASuChat() async throws {
        let mio = mensaje("luego", .pending)
        let base = agenteConversacion(Registro(), inicial: vista([turno("t1")], entradas: [.message(mio)]))
        let agent = try FakeAgent { req in if case .withdraw = req { [.withdrawn] } else { base(req) } }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.puedeEnviarYa(pendiente: mio) })
        await conv.enviarYa(pendiente: mio)
        link.alCambiar(vista(id: "c2"))
        #expect(conv.reenvios.isEmpty && conv.texto.isEmpty && conv.aviso == Textos.reenvioEnLaCaja)
        link.alCambiar(vista(id: "c1"))
        #expect(conv.texto == "luego")
    }

    /// Dictated in one, and another opened before its words came: they go to the first one's box.
    @Test func loDictadoVuelveASuChat() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro()))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        link.alCambiar(vista(id: "c2"))
        conv.texto = "para dos"
        link.alCambiar(vista(id: "c2", draft: "enciende la luz"))
        #expect(conv.texto == "para dos" && conv.aviso == Textos.dictadoEnSuChat)
        link.alCambiar(vista(id: "c1", draft: "enciende la luz"))
        #expect(conv.texto == "enciende la luz")
    }

    /// The microphone pressed in the other one while the words of the first still come: refused,
    /// and they still go to the first one's box.
    @Test func unaTomaRechazadaNoSeQuedaLoDictado() async throws {
        let base = agenteConversacion(Registro())
        let tomas = Registro()
        let agent = try FakeAgent { r in
            if case .captureEnd = r { return [.captureEnded, .conversation(vista(id: "c2", activity: .transcribing))] }
            guard case .captureStart = r else { return base(r) }
            tomas.anotar(r)
            return tomas.pedidos.count == 1 ? base(r) : [.captureRefused(WireCaptureRefused(reason: .busy))]
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        conv.parar()
        #expect(await esperar { conv.transcribiendo && conv.toma == .ninguna })
        conv.grabar()
        #expect(await esperar { conv.toma == .ninguna && tomas.pedidos.count == 2 })
        link.alCambiar(vista(id: "c2", draft: "enciende la luz"))
        #expect(conv.texto.isEmpty)
        link.alCambiar(vista(id: "c1", draft: "enciende la luz"))
        #expect(conv.texto == "enciende la luz")
    }

    /// Dictated while the first message creates the conversation: the draft goes on in it.
    @Test func loDictadoSigueEnLaRecienCreada() async throws {
        let base = agenteConversacion(Registro(), inicial: vista(id: nil))
        let agent = try FakeAgent { r in
            switch r {
            case .sendText: [.textAccepted]
            case .captureStart: [.captureStarted, .conversation(vista(id: nil, activity: .recording))]
            default: base(r)
            }
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista != nil })
        conv.texto = "hola"
        await conv.enviar()
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        link.alCambiar(vista(id: "c9"))
        link.alCambiar(vista(id: "c9", draft: "enciende la luz"))
        #expect(conv.texto == "enciende la luz")
    }

    @Test func losBorradoresNoSobrevivenALaCuenta() async throws {
        let agent = try FakeAgent(agenteConversacion(Registro()))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        conv.texto = "para uno"
        link.alCambiar(vista(id: "c2"))
        conv.olvidarCuenta()
        link.alCambiar(vista(id: "c1"))
        #expect(conv.texto.isEmpty)
    }

    /// The connection drops with another one opening: the box is not left without sending.
    @Test func unaCaidaNoDejaLaCajaBloqueada() async throws {
        let agent = try FakeAgent(cerrarTras: { if case .openConversation = $0 { true } else { false } }) { r in
            if case .openConversation = r { return [.conversationOpened] }
            return agenteConversacion(Registro())(r)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { conv.vista?.id == "c1" })
        await conv.abrir("c2")
        #expect(await esperar { conv.vivo && agent.accepted >= 2 })
        conv.texto = "hola"
        #expect(conv.puedeEnviar)
    }
}
