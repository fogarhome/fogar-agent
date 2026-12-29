import FogarWire
import Foundation
import Observation
import Testing
@testable import FogarDesktop

// H5 batch C: the conversation helpers and the shell read small snapshots of the view
// (`ConversationLink.cabecera`, `resumen`, `enDirecto`), each written only when it changes, instead
// of `vista`, which is replaced on every streamed token. Two checks, on a LIVE link (offline, most
// helpers stop at `link.enlace` and never read the view, which would hide the fan-out):
// - a budget: over the 400 tokens of `RepintadoPorToken`, the readers moved to the snapshots are
//   invalidated at most once, while the thread and the growing row still follow every token;
// - an equivalence: the helpers as they were computed from `vista` (copied below from
//   Conversacion.swift and Vocabulario.swift before the change) equal the new ones in every state
//   of a sequence (connected, recording, playing, tokens, cancel, another conversation, account
//   change, sign-out, offline).
// Counts are printed as `REPINTADO batch=c ...` so the CI log can be grepped.

/// Every helper the snapshots feed, as one value: computed the old way (`antes`, from `vista`) and
/// the new way (`despues`, the getters).
struct AyudasConversacion: Equatable {
    var vivo: Bool
    var grabando: Bool
    var transcribiendo: Bool
    var sonando: Bool
    var cancelable: Bool
    var enToma: Bool
    var agentes: [String]
    var microListo: EstadoMicro
    var microSinGateway: EstadoMicro
    var primerMensaje: String?
    var hayMasAntiguos: Bool
    var claveAntiguos: String
    /// Where the next older page starts (`Conversacion.desde`: the cursor, else the view's).
    var desde: CursorAntiguos?
    var puedeEnviarYa: Bool
    /// ListaConversaciones: the open id, the default agent, «nothing shown».
    var abierta: String?
    var predeterminado: String?
    var vacia: Bool
    /// FilaAvisos.
    var avisosEnEsteMac: Bool?
    var enDirecto: String
    var pendientes: [WireMessage]
    /// `puedeEscuchar` and `escucha(de:)` for every turn of the view, in order.
    var escuchar: [Bool]
    var escuchas: [WireListenState?]
    /// `puedeEnviarYa(pendiente:)` for every pending message of the view, in order.
    var enviarYa: [Bool]
    var aprendido: Vocabulario.Aprendido?
    var seqAprendido: Int?

    /// The old formulas, verbatim but for the receiver, from the whole view.
    static func antes(_ conv: Conversacion, _ voc: Vocabulario) -> AyudasConversacion {
        let vivo = conv.link.enlace == .viva
        let vista = conv.link.vista
        // `tomaPropia` (private) is only set by a take this app starts (`grabar`), which this test
        // never does: it is false throughout.
        let tomaPropia = false
        let grabando = vivo && vista?.activity == .recording
        let cancelable: Bool = {
            guard vivo, let v = vista else { return false }
            return Conversacion.cancelable(v)
        }()
        let desde = conv.cursor ?? vista.map { CursorAntiguos(antes: $0.older_from, mas: $0.has_older) }
        let hayMas: Bool = {
            guard vivo, vista?.id != nil, vista?.state == .ready, conv.anteriores.count < Conversacion.anterioresMax,
                  let c = desde else { return false }
            return c.mas && (c.antes != nil || (conv.cursor == nil && !(vista?.entries.contains(where: Conversacion.esHistoria) ?? false)))
        }()
        let primer: String? = {
            guard let v = vista, v.id != nil, desde?.mas == false else { return nil }
            return Conversacion.primerMensaje(conv.anteriores + v.entries)
        }()
        let entradas = vista?.entries ?? []
        let turnos = entradas.compactMap { e -> WireTurn? in if case .turn(let t) = e { t } else { nil } }
        let pendientes = Conversacion.pendientes(entradas)
        let aprendido: Vocabulario.Aprendido? = {
            guard vivo else { return nil }
            // `?? retenida`: nothing is undone here, so nothing is kept.
            return Vocabulario.noticia(vista?.learned, descartada: voc.descartada)
        }()
        let transcribiendo = vivo && vista?.activity == .transcribing && tomaPropia
        let sonando: Bool = {
            guard vivo, let e = vista?.listen?.state else { return false }
            return e == .loading || e == .playing
        }()
        let enToma = conv.toma != .ninguna || (grabando && tomaPropia)
        let agentes: [String] = vivo ? (vista?.agents ?? []).compactMap { Textos.nombreSeguro($0) } : []
        let clave = "\(vista?.id ?? "")|\(desde?.antes ?? "")|\(conv.anteriores.count)|\(hayMas)"
        let puedeEnviarYa = conv.puedeEnviar && vista?.id != nil && cancelable
        let avisosEnEsteMac: Bool? = vivo ? vista?.notify_device : nil
        let escuchar: [Bool] = turnos.map { t -> Bool in
            vivo && vista?.id != nil && vista?.read_only == false && Conversacion.escuchable(t)
        }
        let escuchas: [WireListenState?] = turnos.map { t -> WireListenState? in
            vivo ? Conversacion.escucha(de: t, en: vista?.listen, conversacion: vista?.id) : nil
        }
        let enviarYa: [Bool] = pendientes.map { m -> Bool in
            let abiertaYLista = vista?.id != nil && vista?.read_only == false && vista?.state == .ready
            let libre = conv.reenvios.isEmpty && !conv.enviando && !conv.quitando.contains(m.id)
            return vivo && m.mine && m.state == .pending && !m.id.isEmpty && abiertaYLista && libre
        }
        return AyudasConversacion(
            vivo: vivo,
            grabando: grabando,
            transcribiendo: transcribiendo,
            sonando: sonando,
            cancelable: cancelable,
            enToma: enToma,
            agentes: agentes,
            microListo: microAntes(enlace: conv.link.enlace, vista: vista, listo: true),
            microSinGateway: microAntes(enlace: conv.link.enlace, vista: vista, listo: false),
            primerMensaje: primer,
            hayMasAntiguos: hayMas,
            claveAntiguos: clave,
            desde: desde,
            puedeEnviarYa: puedeEnviarYa,
            abierta: vista?.id,
            predeterminado: vista?.default_agent,
            vacia: vista?.entries.isEmpty ?? true,
            avisosEnEsteMac: avisosEnEsteMac,
            enDirecto: vista?.live ?? "",
            pendientes: pendientes,
            escuchar: escuchar,
            escuchas: escuchas,
            enviarYa: enviarYa,
            aprendido: aprendido,
            seqAprendido: vista?.learned?.seq)
    }

    /// `Conversacion.estadoMicro(enlace:vista:listo:)` as it was.
    static func microAntes(enlace: EnlaceConversacion, vista: WireConversation?, listo: Bool) -> EstadoMicro {
        switch enlace {
        case .soloAppFirmada: return .soloAppFirmada
        case .viva: break
        default: return .sinConexion
        }
        guard let v = vista, listo else { return .sinConexion }
        switch v.mic {
        case .notDetermined: return .pedirPermiso
        case .denied, .restricted: return .denegado
        case .unknown: return .desconocido
        case .granted: break
        }
        return v.transcriber == .up ? .listo : .sinTranscriptor
    }

    /// The getters, and what the list and FilaAvisos read now.
    static func despues(_ conv: Conversacion, _ voc: Vocabulario) -> AyudasConversacion {
        let entradas = conv.vista?.entries ?? []
        let turnos = entradas.compactMap { e -> WireTurn? in if case .turn(let t) = e { t } else { nil } }
        let avisosEnEsteMac: Bool? = conv.vivo ? conv.cabecera?.notify_device : nil
        let escuchar: [Bool] = turnos.map { t -> Bool in conv.puedeEscuchar(t) }
        let escuchas: [WireListenState?] = turnos.map { t -> WireListenState? in conv.escucha(de: t) }
        let enviarYa: [Bool] = Conversacion.pendientes(entradas).map { m -> Bool in conv.puedeEnviarYa(pendiente: m) }
        return AyudasConversacion(
            vivo: conv.vivo,
            grabando: conv.grabando,
            transcribiendo: conv.transcribiendo,
            sonando: conv.sonando,
            cancelable: conv.cancelable,
            enToma: conv.enToma,
            agentes: conv.agentes,
            microListo: conv.estadoMicro(listo: true),
            microSinGateway: conv.estadoMicro(listo: false),
            primerMensaje: conv.primerMensaje,
            hayMasAntiguos: conv.hayMasAntiguos,
            claveAntiguos: conv.claveAntiguos,
            desde: conv.desde,
            puedeEnviarYa: conv.puedeEnviarYa,
            abierta: conv.cabecera?.id,
            predeterminado: conv.cabecera?.default_agent,
            vacia: conv.resumen.vacia,
            avisosEnEsteMac: avisosEnEsteMac,
            enDirecto: conv.enDirecto,
            pendientes: conv.resumen.pendientes,
            escuchar: escuchar,
            escuchas: escuchas,
            enviarYa: enviarYa,
            aprendido: voc.aprendido,
            seqAprendido: voc.seqAprendido)
    }
}

@Suite(.serialized, .sinCompetir) struct RepintadoCabecera {
    typealias Escena = RepintadoPorToken

    // MARK: Budget

    @Test func unTokenSoloInvalidaElHiloYLaFilaQueCrece() async throws {
        let respuesta = Escena.respuesta()
        let tokens = Escena.trocear(respuesta, en: Escena.tokens)
        let historia = Escena.historia()
        // Before the turn: one older history entry, the history and the last question, nothing
        // running. The turn's view leaves that first entry out, so it is kept in `anteriores` and
        // every token's view is checked against its history ids (`Conversacion.releida`).
        let antesDelTurno = vista(entradas: [pasado("previa")] + historia, activity: .idle)
        let base = Escena.conversacion(reply: "")
        let fin = vista(entradas: historia + [.turn(Escena.turnoDe("t19", reply: respuesta, acabado: true, pasos: [Escena.paso(1, at: 0)]))],
                        activity: .idle)
        let aprendida = WireLearned(seq: 1, entries: [WireVocabularyEntry(kind: .term, id: 1, term: "Fogar", from: nil, to: nil, learned: true)])
        let conAprendido = vista(entradas: fin.entries, activity: .idle, aprendido: aprendida)
        #expect(base.entries.count == Escena.entradas)

        let lista = (1...30).map { resumen("c\($0)", "Conversación \($0)") }
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: antesDelTurno, lista: lista))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == antesDelTurno && link.lista.count == lista.count })
        #expect(conv.vivo, "the budget means nothing on a link that is not live")
        let voc = Vocabulario(link: link)
        let bandeja = Bandeja(link: link)
        let avisos = Avisos(link: link, enPantalla: false)
        let agente = AgentLink()
        // From here to the end nothing awaits: no other frame of the fake agent gets in between.

        var lectores: [LectorRepintado] = [
            LectorRepintado("grabando") { _ = conv.grabando },
            LectorRepintado("transcribiendo") { _ = conv.transcribiendo },
            LectorRepintado("sonando") { _ = conv.sonando },
            LectorRepintado("agentes") { _ = conv.agentes },
            LectorRepintado("cancelable") { _ = conv.cancelable },
            LectorRepintado("en-toma") { _ = conv.enToma },
            LectorRepintado("estado-micro") {
                _ = conv.estadoMicro(listo: true)
                _ = conv.estadoMicro(listo: false)
            },
            LectorRepintado("primer-mensaje") { _ = conv.primerMensaje },
            LectorRepintado("hay-mas-antiguos") {
                _ = conv.hayMasAntiguos
                _ = conv.claveAntiguos
            },
            LectorRepintado("puede-enviar-ya") { _ = conv.puedeEnviarYa },
            LectorRepintado("en-directo") { _ = conv.enDirecto },
            LectorRepintado("pendientes") { _ = conv.resumen.pendientes },
            LectorRepintado("voc-aprendido") { _ = voc.aprendido },
            LectorRepintado("voc-seq-aprendido") { _ = voc.seqAprendido },
            // App.swift:100-110: the MenuBarExtra label and its onChange values.
            LectorRepintado("menu-label") {
                _ = IconoModo(agente.state, conv, avisos)
                _ = Textos.titular(agente.state, retirado: agente.accesoRetirado).titulo
                _ = bandeja.pendientes.count
                _ = avisos.alertas.count
                _ = bandeja.items.map(\.id)
                _ = agente.state.status != nil
            },
            // RootView.swift:35, :39 and :42: the window's toolbar.
            LectorRepintado("root-toolbar") {
                _ = conv.sonando
                _ = !bandeja.pendientes.isEmpty || bandeja.mostrar
                _ = avisos.disponible && (!avisos.vacio || avisos.mostrar)
            },
            // ListaConversacionesView.swift as it reads now: body, selection and the open row.
            LectorRepintado("sidebar") {
                let abierta = conv.cabecera?.id
                let agentes = conv.agentes
                let predeterminado = conv.cabecera?.default_agent
                _ = agente.state.status?.account?.admin == true
                _ = !conv.vivo || abierta == nil && conv.resumen.vacia || !agentes.isEmpty && predeterminado == nil
                _ = conv.grupos != nil && agente.state.status?.read_only != true
                _ = conv.avisoLista(listo: agente.state.status?.phase == .ready)
                _ = conv.abriendo ?? conv.cabecera?.id
                let secciones = Conversacion.secciones(conv.lista, catalogo: conv.grupos)
                for s in secciones {
                    for c in s.conversaciones {
                        _ = conv.vivo
                        if c.id == abierta { _ = conv.primerMensaje }
                    }
                }
            },
            // AjustesGeneral.swift: FilaAvisos.
            LectorRepintado("fila-avisos") {
                _ = conv.vivo ? conv.cabecera?.notify_device : nil
                _ = avisos.disponible
                _ = conv.errorAvisos
                _ = conv.cambiandoAvisos
            },
            // VocabularioView.swift:16, :21 and :23: the «Aprendido» notice.
            LectorRepintado("aviso-aprendido") {
                _ = voc.aprendido
                _ = voc.aprendido?.seq
                _ = voc.seqAprendido
            },
            // AjustesView.swift:81 and :85: Ajustes' root.
            LectorRepintado("ajustes-root") {
                _ = agente.state.status?.phase == .ready
                _ = voc.seqAprendido
            },
            // Still per token, by design: the thread takes the whole view (ConversacionView.swift:86).
            LectorRepintado("hilo") { _ = conv.vista },
        ]
        func paso(_ r: WireResponse) -> [Int] {
            for i in lectores.indices { lectores[i].armar() }
            let antes = lectores.map(\.invalidaciones)
            link.recibir(r)
            for i in lectores.indices { lectores[i].anotar() }
            return zip(lectores, antes).map { $0.invalidaciones - $1 }
        }
        // Never a fallback: a misspelt name must not silently pick another reader.
        func indice(_ nombre: String) -> Int { lectores.firstIndex { $0.nombre == nombre }! }

        // The turn starts (the patches are numbered from this whole view).
        #expect(!conv.cancelable)
        let inicio = paso(.conversation(base))
        #expect(conv.cancelable)
        #expect(conv.anteriores.count == 1, "the entry the view left out is kept")

        let conjuntos = MedidasConversacion.conjuntosHistoria
        let consultas = MedidasConversacion.consultasHistoria
        var filaCreciente = Escena.fila(conv, en: Escena.creciente)
        var filaAntigua = Escena.fila(conv, en: Escena.antigua)
        var cambiosCreciente = 0
        var cambiosAntigua = 0
        var porToken = [Int](repeating: 0, count: lectores.count)
        for (n, token) in tokens.enumerated() {
            let d = paso(Escena.parche(n + 1, token))
            for i in porToken.indices { porToken[i] += d[i] }
            let creciente = Escena.fila(conv, en: Escena.creciente)
            if creciente != filaCreciente { cambiosCreciente += 1 }
            filaCreciente = creciente
            let antigua = Escena.fila(conv, en: Escena.antigua)
            if antigua != filaAntigua { cambiosAntigua += 1 }
            filaAntigua = antigua
        }
        let conjuntosPorToken = MedidasConversacion.conjuntosHistoria - conjuntos
        let consultasPorToken = MedidasConversacion.consultasHistoria - consultas

        // The turn ends, then the gateway learns a word.
        let alTerminar = paso(.conversation(fin))
        #expect(!conv.cancelable)
        let aprendido = paso(.conversation(conAprendido))
        #expect(voc.seqAprendido == 1 && voc.aprendido?.seq == 1)

        for (i, l) in lectores.enumerated() {
            print("REPINTADO batch=c reader=\(l.nombre) invalidations=\(porToken[i]) tokens=\(tokens.count) "
                + "turn_start=\(inicio[i]) turn_end=\(alTerminar[i]) learned=\(aprendido[i])")
        }
        print("REPINTADO batch=c reader=row-growing invalidations=\(cambiosCreciente) tokens=\(tokens.count)")
        print("REPINTADO batch=c reader=row-older invalidations=\(cambiosAntigua) tokens=\(tokens.count)")
        print("REPINTADO batch=c work=history-id-sets count=\(conjuntosPorToken) lookups=\(consultasPorToken) "
            + "kept=\(conv.anteriores.count) tokens=\(tokens.count)")

        // The budget: what moved to the snapshots no longer follows the tokens.
        for (i, l) in lectores.enumerated() where l.nombre != "hilo" {
            #expect(porToken[i] <= 1, "\(l.nombre): \(porToken[i]) invalidations over \(tokens.count) tokens")
        }
        // What must still follow them does.
        #expect(porToken[indice("hilo")] == tokens.count)
        #expect(cambiosCreciente == tokens.count)
        #expect(cambiosAntigua == 0)
        #expect(consultasPorToken == tokens.count, "every token's view is checked against the kept history")
        #expect(conjuntosPorToken == 0, "the history ids are not gathered again per token")
        // A real change still reaches its readers, once.
        #expect(inicio[indice("cancelable")] == 1)
        #expect(alTerminar[indice("cancelable")] == 1)
        for nombre in ["voc-aprendido", "voc-seq-aprendido", "aviso-aprendido", "ajustes-root"] {
            #expect(aprendido[indice(nombre)] == 1, "\(nombre) sees the learned notice")
        }
        #expect(link.vista == conAprendido)
        withExtendedLifetime(agent) {}
    }

    // MARK: Equivalence

    /// Old and new helpers agree, the snapshots match the view, and the link is as live as expected.
    static func comparar(_ paso: String, _ conv: Conversacion, _ voc: Vocabulario, vivo: Bool) -> AyudasConversacion {
        let antes = AyudasConversacion.antes(conv, voc)
        let despues = AyudasConversacion.despues(conv, voc)
        #expect(conv.vivo == vivo, "\(paso): live")
        #expect(antes == despues, "\(paso): old \(antes) / new \(despues)")
        #expect(conv.cabecera == conv.vista.map { CabeceraConversacion($0) }, "\(paso): header")
        #expect(conv.resumen == (conv.vista.map { ResumenEntradas($0.entries) } ?? ResumenEntradas()), "\(paso): summary")
        #expect(conv.enDirecto == (conv.vista?.live ?? ""), "\(paso): live text")
        // The helpers of #148, word for word as they read the whole view.
        let sinEmpezar = conv.vista.map { v in
            v.state == .ready && v.entries.isEmpty && conv.anteriores.isEmpty && !conv.hayMasAntiguos
                && !Conversacion.cancelable(v) && conv.abriendo == nil
        } ?? true
        #expect(conv.sinEmpezar == sinEmpezar, "\(paso): new chat")
        for permisos in [[], [CuerposPorPantalla.permiso("p", conv.vista?.id ?? "c1")], [CuerposPorPantalla.permiso("p", "otro")]] {
            let trabajando = conv.vista.map { v in Conversacion.cancelable(v) && !permisos.contains { $0.conversation == v.id } } ?? false
            #expect(conv.trabajando(permisos: permisos) == trabajando, "\(paso): at work, \(permisos.count) permissions")
        }
        var dicha: String?
        if let v = conv.vista, v.state == .ready, case .turn(let t)? = v.entries.last, t.outcome == .done, !t.turn_id.isEmpty { dicha = t.reply }
        #expect((conv.cabecera?.state == .ready ? conv.resumen.ultimaHecha : nil) == dicha, "\(paso): reply read out")
        print("REPINTADO batch=c equivalence step=\(paso) equal=\(antes == despues)")
        return despues
    }

    @Test func lasAyudasDicenLoMismoQueConLaVistaEntera() async throws {
        let aprendida = { (seq: Int) in
            WireLearned(seq: seq, entries: [WireVocabularyEntry(kind: .term, id: seq, term: "Fogar", from: nil, to: nil, learned: true)])
        }
        let historia: [WireEntry] = [.message(mensaje("Hola")), .turn(turno("t1", outcome: .done, reply: "Hecho."))]
        // "Mal nombre" is not a safe name: `agentes` leaves it out.
        let inicial = vista(entradas: historia, agentes: ["Cocina", "Salon", "Mal nombre"], porDefecto: "Cocina", avisos: false)
        let base = agenteConversacion(Registro(), inicial: inicial)
        // One older page, for the paging steps below (it goes on a connection of its own).
        let agent = try FakeAgent { req in
            if case .loadOlder(let l) = req, l.before == "h1" {
                return [.olderPage(WireOlderPage(conversation: "p1", entries: [pasado("h0")], has_more: false, next: nil))]
            }
            return base(req)
        }
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == inicial })
        let voc = Vocabulario(link: link)
        var a: AyudasConversacion

        a = Self.comparar("connected", conv, voc, vivo: true)
        #expect(a.agentes == ["Cocina", "Salon"])
        #expect(a.primerMensaje == "Hola")
        #expect(a.escuchar == [true])
        #expect(a.avisosEnEsteMac == false)

        link.recibir(.conversation(vista(entradas: historia, activity: .recording, live: "enciende la", agentes: ["Cocina"])))
        a = Self.comparar("recording", conv, voc, vivo: true)
        #expect(a.grabando && a.enDirecto == "enciende la")
        // A partial: a patch with only a new header.
        let parcial = vista(entradas: [], activity: .recording, live: "enciende la luz", agentes: ["Cocina"])
        link.recibir(.conversationPatch(WireConversationPatch(seq: 1, head: parcial, drop: 0, keep: 2, append: nil, tail: [], count: 2)))
        a = Self.comparar("recording-partial", conv, voc, vivo: true)
        #expect(a.grabando && a.enDirecto == "enciende la luz")

        link.recibir(.conversation(vista(entradas: historia, activity: .transcribing)))
        _ = Self.comparar("transcribing", conv, voc, vivo: true)

        let suena = { (estado: WireListenState) in
            vista(entradas: historia, escucha: WireListenView(conversation: "c1", turn_id: "t1", history_id: nil, state: estado))
        }
        link.recibir(.conversation(suena(.loading)))
        a = Self.comparar("listen-loading", conv, voc, vivo: true)
        #expect(a.sonando && a.escuchas == [.loading])
        link.recibir(.conversation(suena(.playing)))
        a = Self.comparar("playing", conv, voc, vivo: true)
        #expect(a.sonando && a.escuchas == [.playing])
        link.recibir(.conversation(suena(.failed)))
        a = Self.comparar("listen-failed", conv, voc, vivo: true)
        #expect(!a.sonando)

        // A turn starts, streams and gets a message queued behind it, ends with the message still
        // waiting, then another reply is cancelled.
        // Something typed in the box, so «Enviar ya» can be offered while the reply runs.
        conv.texto = "¿y el salón?"
        let pregunta = historia + [.message(mensaje("¿Y la cocina?"))]
        link.recibir(.conversation(vista(entradas: pregunta + [.turn(turno("t2"))], activity: .awaitingReply)))
        a = Self.comparar("turn-start", conv, voc, vivo: true)
        #expect(a.cancelable && a.puedeEnviarYa)
        #expect(a.escuchar == [true, false])
        for (n, token) in ["La ", "cocina ", "está ", "a ", "20 °C."].enumerated() {
            link.recibir(.conversationPatch(WireConversationPatch(seq: UInt32(n + 1), head: nil, drop: 0, keep: 4, append: token, tail: [], count: 4)))
            a = Self.comparar("token-\(n + 1)", conv, voc, vivo: true)
            #expect(a.cancelable)
        }
        let enMarcha = WireEntry.turn(turno("t2", reply: "La cocina está a 20 °C."))
        link.recibir(.conversation(vista(entradas: pregunta + [enMarcha, .message(mensaje("otra", .pending))], activity: .awaitingReply)))
        a = Self.comparar("pending", conv, voc, vivo: true)
        #expect(a.pendientes.count == 1 && a.enviarYa == [true])
        let terminado = WireEntry.turn(turno("t2", outcome: .done, reply: "La cocina está a 20 °C."))
        link.recibir(.conversation(vista(entradas: pregunta + [terminado, .message(mensaje("otra", .pending))])))
        a = Self.comparar("pending-idle", conv, voc, vivo: true)
        #expect(a.cancelable, "a waiting message alone makes Cancel make sense")
        let cancelada = vista(entradas: pregunta + [.turn(turno("t2", outcome: .cancelled, reply: "La cocina"))])
        link.recibir(.conversation(cancelada))
        a = Self.comparar("cancel", conv, voc, vivo: true)
        #expect(!a.cancelable && a.pendientes.isEmpty)

        // The learned notice, then dismissed.
        link.recibir(.conversation(vista(entradas: cancelada.entries, aprendido: aprendida(1))))
        a = Self.comparar("learned", conv, voc, vivo: true)
        #expect(a.aprendido?.seq == 1 && a.seqAprendido == 1)
        voc.cerrar(1)
        a = Self.comparar("learned-dismissed", conv, voc, vivo: true)
        #expect(a.aprendido == nil && a.seqAprendido == 1)

        // Other conversations: read-only with older history to page, still loading, no history ids.
        link.recibir(.conversation(vista(entradas: [pasado("h1"), pasado("h2"), .message(mensaje("Buenas"))], id: "c2",
                                         mic: .notDetermined, transcriber: .down, notice: .silenceCut, soloLectura: true,
                                         masAntiguos: true, desde: "h1")))
        a = Self.comparar("other-conversation", conv, voc, vivo: true)
        #expect(a.hayMasAntiguos)
        #expect(a.microListo == .pedirPermiso)
        #expect(a.primerMensaje == nil)
        link.recibir(.conversation(vista(id: "c3", carga: .loading)))
        a = Self.comparar("other-loading", conv, voc, vivo: true)
        #expect(!a.hayMasAntiguos && a.vacia)
        link.recibir(.conversation(vista(entradas: [.message(mensaje("Sin ids"))], id: "c4", masAntiguos: true)))
        a = Self.comparar("older-without-ids", conv, voc, vivo: true)
        #expect(a.hayMasAntiguos, "from the view itself, with none of its history left")
        link.recibir(.conversation(vista(entradas: [.message(mensaje("Primera"))], id: "c5", mic: .denied, transcriber: .degraded)))
        a = Self.comparar("start-known", conv, voc, vivo: true)
        #expect(a.primerMensaje == "Primera" && a.microListo == .denegado)
        // Paging in one conversation: its view drops its first entries (kept in `anteriores`, the
        // cursor taken from the view before), an older page lands, the same view comes again, and
        // a resync carries kept history again (what was kept goes).
        let pagina: [WireEntry] = [pasado("h1"), pasado("h2"), .message(mensaje("m3")), .turn(turno("t3", outcome: .done, reply: "Vale."))]
        link.recibir(.conversation(vista(entradas: pagina, id: "p1", masAntiguos: true, desde: "h1")))
        a = Self.comparar("paged-view", conv, voc, vivo: true)
        #expect(conv.anteriores.isEmpty && conv.cursor == nil)
        #expect(a.desde == CursorAntiguos(antes: "h1", mas: true))
        let recortada = vista(entradas: Array(pagina.dropFirst(2)) + [.message(mensaje("m4"))], id: "p1", masAntiguos: true)
        link.recibir(.conversation(recortada))
        a = Self.comparar("front-dropped", conv, voc, vivo: true)
        #expect(conv.anteriores.count == 2)
        #expect(conv.cursor == CursorAntiguos(antes: "h1", mas: true))
        #expect(a.hayMasAntiguos)
        #expect(a.primerMensaje == nil)
        #expect(a.claveAntiguos == "p1|h1|2|true")
        await conv.verMasAntiguos()
        a = Self.comparar("older-page", conv, voc, vivo: true)
        #expect(conv.anteriores.count == 3)
        #expect(a.desde == CursorAntiguos(antes: nil, mas: false))
        #expect(!a.hayMasAntiguos)
        #expect(a.primerMensaje == "h0", "the start is known: the first message of the older page")
        #expect(a.claveAntiguos == "p1||3|false")
        link.recibir(.conversation(recortada))
        a = Self.comparar("same-view-again", conv, voc, vivo: true)
        #expect(conv.anteriores.count == 3)
        link.recibir(.conversation(vista(entradas: [pasado("h2")] + recortada.entries, id: "p1")))
        a = Self.comparar("resync", conv, voc, vivo: true)
        #expect(conv.anteriores.isEmpty && conv.cursor == nil)
        link.recibir(.conversation(vista(id: nil, agentes: ["Cocina"])))
        a = Self.comparar("new", conv, voc, vivo: true)
        #expect(a.abierta == nil)
        #expect(a.vacia)
        #expect(a.predeterminado == nil)

        // Another account (live: the agent pushes the next person's view itself).
        conv.olvidarCuenta()
        voc.olvidarCuenta()
        _ = Self.comparar("account-change", conv, voc, vivo: true)
        link.recibir(.conversation(vista(entradas: [.message(mensaje("Otra cuenta"))], id: "d1", aprendido: aprendida(2))))
        a = Self.comparar("account-change-view", conv, voc, vivo: true)
        #expect(a.abierta == "d1" && a.aprendido?.seq == 2)

        // Signed out while live: the agent pushes the emptied view.
        conv.olvidarCuenta()
        voc.olvidarCuenta()
        _ = Self.comparar("sign-out", conv, voc, vivo: true)
        link.recibir(.conversation(vista(id: nil)))
        _ = Self.comparar("sign-out-view", conv, voc, vivo: true)

        // Offline with a stale view: everything gated by the connection goes false, the rest stays.
        let viva = vista(entradas: historia, id: "e1", activity: .recording, live: "algo", agentes: ["Cocina"],
                         porDefecto: "Cocina", avisos: true,
                         escucha: WireListenView(conversation: "e1", turn_id: "t1", history_id: nil, state: .playing),
                         aprendido: aprendida(3))
        link.recibir(.conversation(viva))
        a = Self.comparar("before-offline", conv, voc, vivo: true)
        #expect(a.grabando && a.sonando)
        #expect(a.aprendido?.seq == 3)
        link.stop()
        #expect(await esperar { !conv.vivo })
        a = Self.comparar("offline-stale", conv, voc, vivo: false)
        #expect(!a.grabando && !a.sonando)
        #expect(a.agentes.isEmpty)
        #expect(a.aprendido == nil)
        #expect(a.seqAprendido == 3, "not gated by the connection, as before")
        #expect(a.abierta == "e1")
        #expect(a.microListo == .sinConexion && a.avisosEnEsteMac == nil)

        // The connection drops in the middle of a turn: still at work, only not cancelable.
        link.recibir(.conversation(vista(entradas: pregunta + [.turn(turno("t2", reply: "La"))], activity: .awaitingReply)))
        a = Self.comparar("offline-mid-turn", conv, voc, vivo: false)
        #expect(conv.trabajando(permisos: []) && !a.cancelable && !conv.sinEmpezar)

        // Signed out offline: what was on show goes at once.
        conv.olvidarCuenta()
        voc.olvidarCuenta()
        a = Self.comparar("signed-out-offline", conv, voc, vivo: false)
        #expect(conv.vista == nil)
        #expect(conv.cabecera == nil)
        #expect(a.vacia)
        #expect(a.seqAprendido == nil)
        withExtendedLifetime(agent) {}
    }
}
