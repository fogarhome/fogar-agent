import FogarWire
import Foundation
import Observation
import Testing
@testable import FogarDesktop

// How much work one long streamed reply costs the app per token, counted without any UI (the
// H5 audits, `informes/agent/zonas/H5-ui-*.md`). A baseline: it prints today's counts and asserts
// only that the scenario ran. Later fixes add budgets on the same lines.
//
// Each reader replays the observed reads of one view body (file:line in its comment) inside
// `withObservationTracking`, and counts in how many tokens they were invalidated: a body whose
// reads are invalidated runs again. Rows read no model: they run again when their inputs differ,
// so they are counted by comparing what `Hilo` hands them before and after each token.
//
// Every count is printed as `REPINTADO …` so the CI log can be grepped.

/// Set by an observation's `onChange`. `withObservationTracking` calls `onChange` synchronously,
/// on the thread that makes the change (the main actor here, inside `ConversationLink.recibir`),
/// and the test reads the flag only after that call returned, on that same thread: there is never
/// a concurrent access. `@unchecked Sendable` only because `onChange` must be `@Sendable`.
nonisolated final class MarcaRepintado: @unchecked Sendable {
    var tocada = false
}

/// One view body's observed reads, and how many tokens invalidated them.
struct LectorRepintado {
    let nombre: String
    let lee: () -> Void
    private(set) var invalidaciones = 0
    private var marca: MarcaRepintado?

    init(_ nombre: String, _ lee: @escaping () -> Void) {
        self.nombre = nombre
        self.lee = lee
    }

    /// Registers the reads again when the last registration fired (or there is none yet): an
    /// observation fires once, so after each change it has to be armed again.
    mutating func armar() {
        if let actual = marca, !actual.tocada { return }
        let nueva = MarcaRepintado()
        let leer = lee
        withObservationTracking { leer() } onChange: { nueva.tocada = true }
        marca = nueva
    }

    /// After a token: counts it when it invalidated these reads.
    mutating func anotar() {
        if marca?.tocada == true { invalidaciones += 1 }
    }
}

/// What `Hilo.fila` hands one row (ConversacionView.swift:244-248): `Entrada(entrada:escuchar:escucha:)`.
/// `Entrada` and `TurnoVista` read nothing observed, so a row's body runs again only when this changes.
struct FilaRepintado: Equatable {
    let entrada: WireEntry
    let escuchar: Bool
    let escucha: WireListenState?
}

/// The Markdown work the growing row's body does, summed over the tokens.
struct TrabajoRepintado {
    /// Whole passes of `BloquesMarkdown.tramos` over (part of) the reply, and the UTF-8 bytes read.
    var lecturas = 0
    var bytesLeidos = 0
    /// `RespuestaMarkdown.texto` calls (an `AttributedString` built each), and the bytes handed in.
    var textos = 0
    var bytesTextos = 0
}

@Suite(.serialized, .sinCompetir) struct RepintadoPorToken {
    static let tokens = 400
    /// 19 exchanges of history, one more question, and the turn that grows: 40 entries.
    static let entradas = 40
    /// The growing row, and an older finished turn that never changes.
    static let creciente = 39
    static let antigua = 21

    /// A reply of about 4 KB: headings, paragraphs (consecutive ones are one block), a nested list
    /// and a code block, eight times over.
    static func respuesta() -> String {
        (1...8).map { n in
            """
            ## Paso \(n): el salón

            Primero miré cómo está la casa ahora mismo. La luz del salón sigue encendida y la \
            temperatura es de 21,5 °C, algo por encima de lo que pediste anoche.

            Esto es lo que voy a hacer, en este orden:

            - Bajar la calefacción a **20 °C**.
            - Apagar la luz del salón a las 23:00.
              - Si hay alguien en el sofá, esperar diez minutos.
            - Avisarte en el móvil cuando termine.

            ```yaml
            alias: salon_noche_\(n)
            trigger: { platform: time, at: "23:00" }
            ```

            Si prefieres otra hora, dímelo y lo cambio en [el panel](https://fogar.example/a/\(n)).


            """
        }.joined()
    }

    /// The reply cut into `n` pieces by characters (never inside one), none empty.
    static func trocear(_ s: String, en n: Int) -> [String] {
        let letras = Array(s)
        return (0..<n).map { k in String(letras[(k * letras.count / n)..<((k + 1) * letras.count / n)]) }
    }

    static func paso(_ n: UInt32, at: UInt32) -> WireStep {
        WireStep(step: n, name: "buscar_entidades", state: .done, ms: 420 * n, detail: nil, at: at, io: false)
    }

    static func turnoDe(_ id: String, reply: String, acabado: Bool, pasos: [WireStep]) -> WireTurn {
        WireTurn(turn_id: id, source: .mine, by_name: nil, by_self: true, reply: reply, progress: nil, tool: nil,
                 outcome: acabado ? .done : nil, error_code: nil, history_id: nil, steps: pasos)
    }

    /// A finished reply of the history: a paragraph, a list and, in some, code.
    static func respuestaCorta(_ i: Int) -> String {
        "Hecho, \(i). He mirado la casa:\n\n- Luces: **apagadas**.\n- Puertas: cerradas.\n\n"
            + (i % 2 == 0 ? "```\nestado: ok \(i)\n```\n\n" : "") + "¿Algo más?"
    }

    /// Questions and finished turns (every third with two steps), then the last question.
    static func historia() -> [WireEntry] {
        (0..<20).flatMap { i -> [WireEntry] in
            let pregunta = WireEntry.message(mensaje("Pregunta \(i): ¿cómo va la casa?"))
            guard i < 19 else { return [pregunta] }
            let r = respuestaCorta(i)
            let pasos = i % 3 == 0 ? [paso(1, at: 0), paso(2, at: UInt32(r.utf16.count / 2))] : []
            return [pregunta, .turn(turnoDe("t\(i)", reply: r, acabado: true, pasos: pasos))]
        }
    }

    /// The open conversation while Fogar writes `reply`: one step done before the text.
    static func conversacion(reply: String) -> WireConversation {
        vista(entradas: historia() + [.turn(turnoDe("t19", reply: reply, acabado: false, pasos: [paso(1, at: 0)]))],
              activity: .awaitingReply)
    }

    /// The patch the agent sends for one token (`fogar-host::ipc_wire`, v23): no head, every entry
    /// kept, the text appended to the last turn.
    static func parche(_ seq: Int, _ token: String) -> WireResponse {
        .conversationPatch(WireConversationPatch(seq: UInt32(seq), head: nil, drop: 0, keep: UInt32(entradas),
                                                 append: token, tail: [], count: UInt32(entradas)))
    }

    /// Replays `Hilo.fila` (ConversacionView.swift:244-248) for the row at `i`.
    static func fila(_ conv: Conversacion, en i: Int) -> FilaRepintado? {
        guard let todas = conv.vista?.entries, todas.indices.contains(i) else { return nil }
        let e = todas[i]
        guard case .turn(let t) = e, conv.puedeEscuchar(t), !Conversacion.sigueMasAbajo(todas, en: i) else {
            return FilaRepintado(entrada: e, escuchar: false, escucha: nil)
        }
        return FilaRepintado(entrada: e, escuchar: true, escucha: conv.escucha(de: t))
    }

    /// What `TurnoVista.body` parses for `t` (ConversacionView.swift:486,494): `Pasos.piezas`, which
    /// with steps reads the whole reply once through `BloquesMarkdown.tramos` (Pasos.swift:32,
    /// counted here as that pass), then `BloquesMarkdown.leer` on each text piece, then
    /// `RespuestaBloques` on its blocks. Nested quotes read again inside `tramos` are not counted.
    static func pintar(_ t: WireTurn, en trabajo: inout TrabajoRepintado) {
        let piezas = Pasos.piezas(t.reply, t.steps)
        if !t.steps.isEmpty {
            trabajo.lecturas += 1
            trabajo.bytesLeidos += t.reply.utf8.count
        }
        let terminado = t.outcome != nil
        for case .texto(let reply) in piezas {
            let bloques = BloquesMarkdown.leer(reply)
            trabajo.lecturas += 1
            trabajo.bytesLeidos += reply.utf8.count
            textos(bloques, tarjetas: terminado, en: &trabajo)
        }
    }

    /// The `AttributedString`s `RespuestaBloques.body` builds for `bloques`: two per text in `prosa`
    /// (RespuestaBloques.swift:72 and :75), one per table cell (:145), none for code or a rule.
    static func textos(_ bloques: [Bloque], tarjetas: Bool, en trabajo: inout TrabajoRepintado) {
        for b in bloques {
            switch b {
            case .parrafo(let s), .titulo(_, let s):
                prosa(s, tarjetas: tarjetas, en: &trabajo)
            case .lista(let items):
                for e in items { prosa(e.texto, tarjetas: tarjetas, en: &trabajo) }
            case .cita(let dentro):
                textos(dentro, tarjetas: tarjetas, en: &trabajo)
            case let .tabla(cabecera, _, filas):
                for celda in cabecera + filas.flatMap({ $0 }) {
                    _ = RespuestaMarkdown.texto(celda, tarjetas: tarjetas)
                    trabajo.textos += 1
                    trabajo.bytesTextos += celda.utf8.count
                }
            case .codigo, .regla:
                break
            }
        }
    }

    /// `RespuestaBloques.prosa` (RespuestaBloques.swift:71-75): the text, and again for VoiceOver.
    static func prosa(_ s: String, tarjetas: Bool, en trabajo: inout TrabajoRepintado) {
        _ = RespuestaMarkdown.texto(s, tarjetas: tarjetas)
        _ = RespuestaMarkdown.hablado(RespuestaMarkdown.texto(s, tarjetas: tarjetas))
        trabajo.textos += 2
        trabajo.bytesTextos += 2 * s.utf8.count
    }

    @Test func unaRespuestaLargaEnUnaConversacionConHistoria() async throws {
        let respuesta = Self.respuesta()
        let tokens = Self.trocear(respuesta, en: Self.tokens)
        let base = Self.conversacion(reply: "")
        let esperada = Self.conversacion(reply: respuesta)
        #expect(base.entries.count == Self.entradas)

        // Over the real socket, so the link is live (`vivo`): offline, most readers stop at
        // `link.enlace` and never read the view, which would hide the fan-out.
        let lista = (1...30).map { resumen("c\($0)", "Conversación \($0)") }
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: base, lista: lista))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == base && link.lista.count == lista.count })
        let voc = Vocabulario(link: link)
        let bandeja = Bandeja(link: link)
        let avisos = Avisos(link: link, enPantalla: false)
        // Never started: its state stays `.looking`. No reader below depends on it changing.
        let agente = AgentLink()
        // The patches are numbered from this whole view. From here to the end nothing awaits, so
        // no other frame of the fake agent gets in between.
        link.recibir(.conversation(base))

        var lectores = [
            // App.swift:100-101 (the MenuBarExtra label), :103 and :110 (its onChange values).
            LectorRepintado("menu-label") {
                _ = IconoModo(agente.state, conv, avisos)
                _ = Textos.titular(agente.state, retirado: agente.accesoRetirado).titulo
                _ = bandeja.pendientes.count
                _ = avisos.alertas.count
                _ = bandeja.items.map(\.id)
                _ = agente.state.status != nil
            },
            // RootView.swift:35 (`conv.sonando`), :39 and :42: the window's toolbar.
            LectorRepintado("root-toolbar") {
                _ = conv.sonando
                _ = !bandeja.pendientes.isEmpty || bandeja.mostrar
                _ = avisos.disponible && (!avisos.vacio || avisos.mostrar)
            },
            // ListaConversacionesView.swift:20-27, :44, :69, :81, :95 and :153 (the open row's
            // `primerMensaje`): the whole sidebar body.
            // Baseline mirror of the reads BEFORE H5 batch C: it keeps reading `conv.vista`, so it
            // still reports 400 after batch C although the real list now reads the snapshots
            // (RepintadoCabeceraTests counts the new reads).
            LectorRepintado("sidebar") {
                let abierta = conv.vista?.id
                let agentes = conv.agentes
                let predeterminado = conv.vista?.default_agent
                _ = agente.state.status?.account?.admin == true
                let nuevaDesactivada = !conv.vivo || abierta == nil && (conv.vista?.entries.isEmpty ?? true)
                _ = nuevaDesactivada || !agentes.isEmpty && predeterminado == nil
                _ = conv.grupos != nil && agente.state.status?.read_only != true
                _ = conv.avisoLista(listo: agente.state.status?.phase == .ready)
                let secciones = Conversacion.secciones(conv.lista, catalogo: conv.grupos)
                for s in secciones {
                    for c in s.conversaciones where c.id == abierta { _ = conv.primerMensaje }
                }
            },
            // ConversacionView.swift:22, :54, :56, :59, :63, :66, :69 with :97-101, :76-79 and :86
            // (`Hilo(vista: conv.vista)`, before H5 batch D): the conversation section's own body.
            // Baseline mirror of the pre-batch-D reads; RepintadoHiloTests counts the new ones.
            LectorRepintado("conversacion-view") {
                _ = conv.cuenta
                _ = conv.borradorNuevo
                _ = conv.caja
                _ = conv.grabando && conv.enToma
                _ = conv.vista?.notice
                _ = conv.aviso
                if conv.vista?.state == .ready, case .turn(let t)? = conv.vista?.entries.last, t.outcome == .done { _ = t.reply }
                _ = agente.state.status?.phase == .ready
                _ = conv.vista
            },
            // ConversacionView.swift:599-600, :634, :662, :675-677 and :691-695 (`lineaArriba`):
            // `Composicion.body`, the box around the text field.
            LectorRepintado("composicion") {
                let listo = agente.state.status?.phase == .ready
                _ = conv.estadoMicro(listo: listo)
                _ = conv.enToma
                if conv.aviso == nil, !(conv.vivo && conv.vista?.read_only == true), !(conv.vivo && conv.vista?.notice != nil) {
                    _ = conv.link.enlace
                }
                _ = conv.grabando && conv.enToma
                _ = Conversacion.pendientes(conv.vista?.entries ?? []).isEmpty
                if !conv.enToma { _ = conv.transcribiendo }
            },
            // ConversacionView.swift:707 and :716: `CampoTexto`, the text field itself.
            LectorRepintado("campo-texto") {
                _ = conv.texto
                _ = conv.caja
            },
            // ConversacionView.swift:731-755: `BotonDerecho` (send, cancel, «Enviar ya»).
            LectorRepintado("boton-derecho") {
                if conv.cancelable {
                    if conv.puedeEnviarYa { _ = conv.enviando }
                } else {
                    _ = conv.enviando
                    _ = conv.puedeEnviar
                }
                _ = conv.cancelable
            },
            // ConversacionView.swift:368: `Pendientes`, the queue over the box.
            LectorRepintado("pendientes") {
                _ = Conversacion.pendientes(conv.vista?.entries ?? [])
            },
            // ConversacionView.swift:112: `PermisosDeLaConversacion`.
            LectorRepintado("permisos-conversacion") {
                _ = bandeja.de(conversacion: conv.vista?.id)
            },
            // ConversacionView.swift:148-149, :169, :173, :180, :222 and :245-247 for each row:
            // `Hilo.body`, the list of rows (its `vista` comes from :86).
            LectorRepintado("hilo") {
                let todas = conv.vista?.entries ?? []
                _ = conv.anteriores
                if conv.hayMasAntiguos {
                    _ = conv.cargandoAntiguos
                    _ = conv.claveAntiguos
                }
                _ = conv.anclaPagina
                for i in todas.indices where !Conversacion.esPendiente(todas[i]) { _ = Self.fila(conv, en: i) }
            },
            // VocabularioView.swift:16, :21 and :23: the «Aprendido» notice over the box.
            LectorRepintado("aviso-aprendido") {
                _ = voc.aprendido
                _ = voc.aprendido?.seq
                _ = voc.seqAprendido
            },
            // AjustesView.swift:81 and :85: Ajustes' root (its :79 task only reads more on Voz).
            LectorRepintado("ajustes-root") {
                _ = agente.state.status?.phase == .ready
                _ = voc.seqAprendido
            },
            // `conv.grabando` alone, as MenuBarView.swift:172 and :285 and ConversacionView.swift:768 read it.
            LectorRepintado("grabando") { _ = conv.grabando },
            // `conv.agentes` alone, as ListaConversacionesView.swift:26 reads it.
            LectorRepintado("agentes") { _ = conv.agentes },
        ]

        var filaCreciente = Self.fila(conv, en: Self.creciente)
        var filaAntigua = Self.fila(conv, en: Self.antigua)
        var cambiosCreciente = 0
        var cambiosAntigua = 0
        var trabajo = TrabajoRepintado()
        var aplicados = 0

        for (n, token) in tokens.enumerated() {
            for i in lectores.indices { lectores[i].armar() }
            let antes = link.vista?.entries.last
            link.recibir(Self.parche(n + 1, token))
            for i in lectores.indices { lectores[i].anotar() }

            if case .turn(let a)? = antes, case .turn(let d)? = link.vista?.entries.last, d.reply == a.reply + token {
                aplicados += 1
            }
            let creciente = Self.fila(conv, en: Self.creciente)
            if creciente != filaCreciente { cambiosCreciente += 1 }
            filaCreciente = creciente
            let antigua = Self.fila(conv, en: Self.antigua)
            if antigua != filaAntigua { cambiosAntigua += 1 }
            filaAntigua = antigua
            // The growing row's body runs once per change of its inputs.
            if case .turn(let t)? = creciente?.entrada { Self.pintar(t, en: &trabajo) }
        }

        for l in lectores {
            print("REPINTADO reader=\(l.nombre) invalidations=\(l.invalidaciones) tokens=\(tokens.count)")
        }
        print("REPINTADO reader=row-growing invalidations=\(cambiosCreciente) tokens=\(tokens.count)")
        print("REPINTADO reader=row-older invalidations=\(cambiosAntigua) tokens=\(tokens.count)")
        print("REPINTADO work=markdown-parses count=\(trabajo.lecturas) bytes=\(trabajo.bytesLeidos) reply_bytes=\(respuesta.utf8.count) tokens=\(tokens.count)")
        print("REPINTADO work=attributed-strings count=\(trabajo.textos) bytes=\(trabajo.bytesTextos) tokens=\(tokens.count)")

        // Sanity only: no budgets yet.
        #expect(tokens.count == Self.tokens)
        #expect(tokens.allSatisfy { !$0.isEmpty })
        #expect(aplicados == Self.tokens, "every patch applied")
        #expect(link.vista == esperada)
        if case .turn(let ultimo)? = link.vista?.entries.last {
            #expect(ultimo.reply == respuesta)
        } else {
            Issue.record("the last entry is not the growing turn")
        }
        #expect(lectores.allSatisfy { $0.invalidaciones >= 0 && $0.invalidaciones <= Self.tokens })
        #expect(cambiosCreciente >= 0 && cambiosAntigua >= 0)
        #expect(trabajo.lecturas >= 0 && trabajo.bytesLeidos >= 0 && trabajo.textos >= 0 && trabajo.bytesTextos >= 0)
        withExtendedLifetime(agent) {}
    }
}
