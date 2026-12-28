import FogarStandinKit
import FogarWire
import Testing

/// The stand-in plays the core's conversation rules (IPC v6); the app is developed against it, so
/// its rules are checked here: the consent point, the list, pending messages and the bounded view.
@Suite struct ConversacionSimuladaTests {
    @Test func textoValidadoComoElNucleo() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        #expect(c.enviarTexto("  \n").respuesta == .textRefused(WireTextRefused(reason: .empty)))
        #expect(c.enviarTexto(String(repeating: "a", count: LimitesConversacion.textoMaxBytes + 1)).respuesta
            == .textRefused(WireTextRefused(reason: .tooLong)))
        c.listo = false
        #expect(c.enviarTexto("hola").respuesta == .textRefused(WireTextRefused(reason: .notReady)))
        c.listo = true
        c.soloLectura = true
        #expect(c.enviarTexto("hola").respuesta == .textRefused(WireTextRefused(reason: .missingScope)))
        c.soloLectura = false
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureStarted)
        #expect(c.enviarTexto("hola").respuesta == .textRefused(WireTextRefused(reason: .recording)))
        _ = c.terminarToma(.discard, conexion: 1)
        #expect(c.enviarTexto("hola").respuesta == .textAccepted)
    }

    @Test func sinNadaAbiertoElTextoCreaUnaConversacion() {
        var c = ConversacionSimulada(ejemplos: true)
        #expect(c.lista.count == 3 && c.abierta == nil && c.vista.id == nil)
        #expect(c.lista.last?.id == "conv-web" && c.lista.last?.title == nil, "one started on the web, not titled yet")
        let r = c.enviarTexto("¿Qué hay para cenar?")
        #expect(r.respuesta == .textAccepted && r.entregado)
        #expect(c.abierta == r.en && c.lista.first?.id == r.en && c.lista.count == 4)
        guard case .message(let m)? = c.entries.last else { Issue.record("no message"); return }
        #expect(m.mine && m.state == .delivered && m.text == "¿Qué hay para cenar?")
        #expect(c.nueva() == .conversationOpened && c.vista.id == nil && c.entries.isEmpty)
        #expect(c.abrir("conv-serie") == .conversationOpened && c.entries.count == 2)
        #expect(c.abrir("no-existe") == .refused(WireRefused(reason: "unknown conversation")))
    }

    /// v18: a conversation being read says so, without entries; «Nueva» is never being read.
    @Test func laCargaSeDiceSoloConUnaAbierta() {
        var c = ConversacionSimulada(ejemplos: true)
        c.carga = .loading
        #expect(c.vista.state == .ready)
        _ = c.abrir("conv-serie")
        #expect(c.vista.state == .loading && c.vista.entries.isEmpty)
        c.carga = .ready
        #expect(c.vista.state == .ready && c.vista.entries.count == 2)
    }

    @Test func pendienteMientrasCorreUnTurnoYEnMarchaArriba() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-compra")
        #expect(c.lista.first?.id == "conv-serie")
        let t = c.abrirTurno(source: .mine, en: "conv-compra")
        #expect(c.lista.first?.id == "conv-compra" && c.lista.first?.running == true)
        let r = c.enviarTexto("y pan")
        #expect(!r.entregado)
        guard case .message(let m)? = c.entries.last else { Issue.record("no message"); return }
        #expect(m.state == .pending)
        #expect(c.cerrar(t, .done) == "y pan")
        #expect(c.lista.first?.running == false)
        guard case .message(let d)? = c.entries.last else { Issue.record("no message"); return }
        #expect(d.state == .delivered)
    }

    @Test func enMarchaCuentaLosTurnosDeTodosLosChats() {
        var c = ConversacionSimulada(ejemplos: true)
        c.listo = true
        #expect(c.enMarcha.isEmpty)
        _ = c.abrir("conv-serie")
        let t = c.abrirTurno(source: .mine, en: "conv-compra")
        c.inicios[t] = 5
        for n in 1...34 as ClosedRange<UInt32> { c.paso(t, n, .done, nombre: "x", detalle: "d", entrada: "secreto") }
        let m = c.enMarcha
        #expect(m.map(\.conversation) == ["conv-compra"] && m[0].since_ms == 5)
        #expect(m[0].steps.count == 32 && m[0].steps_left_out == 2 && m[0].steps.first?.step == 3)
        #expect(m[0].steps.allSatisfy { !$0.io && $0.at == 0 })
        c.cerrar(t, .done)
        #expect(c.enMarcha.isEmpty)
    }

    @Test func cancelarRetiraLoPendiente() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-serie")
        let t = c.abrirTurno(source: .mine, en: "conv-serie")
        _ = c.enviarTexto("me arrepiento")
        c.listo = false
        #expect(c.cancelar() == .turnCancelNotReady)
        c.listo = true
        #expect(c.cancelar() == .turnCancelSent)
        #expect(c.turno(t)?.outcome == .cancelled)
        #expect(!c.entries.contains { if case .message(let m) = $0 { m.text == "me arrepiento" } else { false } })
    }

    @Test func otroDispositivoConSuNombre() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-serie")
        c.mensaje("¿Qué tiempo hace?", en: "conv-serie", mio: false, de: "Cocina")
        let t = c.abrirTurno(source: .mine, en: "conv-serie", por: "Cocina")
        guard case .message(let m) = c.entries[c.entries.count - 2] else { Issue.record("no message"); return }
        #expect(!m.mine && m.from_name == "Cocina")
        #expect(c.turno(t)?.by_name == "Cocina" && c.turno(t)?.by_self == false)
    }

    @Test func laTomaPasaPorElPuntoDeConsentimiento() {
        var c = ConversacionSimulada(mic: .notDetermined, transcriber: .up)
        #expect(c.empezarToma(conexion: 1, suscrita: false) == .captureRefused(WireCaptureRefused(reason: .notSubscribed)))
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .permissionNotDetermined)))
        #expect(c.activity == .idle)
        #expect(c.pedirPermiso(concede: false) == .micPermission(WireMicPermission(state: .denied)))
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .permissionDenied)))
        c.mic = .granted
        // No transcriber reported `up` refuses every take.
        for t in [WireService.down, .unknown] {
            c.transcriber = t
            #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .noTranscriber)))
        }
        c.transcriber = .up
        c.sinMicro = true
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .noMicrophone)))
        c.sinMicro = false
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureStarted)
        #expect(c.empezarToma(conexion: 2, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .busy)))
    }

    @Test func revisarDejaElTextoEnLaCaja() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        _ = c.empezarToma(conexion: 1, suscrita: true)
        c.parcial("enciende la luz")
        #expect(c.vista.live == "enciende la luz")
        // Only the take's own connection ends it.
        #expect(c.terminarToma(.review, conexion: 2).respuesta == .captureEnded && c.activity == .recording)
        let (r, enviar) = c.terminarToma(.review, conexion: 1)
        #expect(r == .captureEnded && enviar == nil)
        #expect(c.vista.draft == "enciende la luz" && c.vista.live.isEmpty && c.activity == .idle)
        #expect(c.terminarToma(.send, conexion: 1).respuesta == .captureEnded)
        _ = c.empezarToma(conexion: 1, suscrita: true)
        c.parcial("apaga la tele")
        #expect(c.terminarToma(.send, conexion: 1).enviar == "apaga la tele")
    }

    /// A dictation from any app: its words go to its owner and never through the shared view.
    @Test func elDictadoDeSistemaNoSeVeEnElChat() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        _ = c.empezarToma(conexion: 1, suscrita: true, sistema: true)
        c.parcial("algo privado")
        #expect(c.vista.live.isEmpty && c.vista.activity == .recording)
        #expect(c.terminarToma(.deliver, conexion: 1).enviar == "algo privado")
        #expect(c.vista.draft == nil && c.entries.isEmpty && c.activity == .transcribing)
        #expect(c.empezarToma(conexion: 2, suscrita: true) == .captureRefused(WireCaptureRefused(reason: .busy)))
        c.entregada()
        #expect(c.activity == .idle)
    }

    @Test func uncorteAutomaticoNuncaEnvia() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        _ = c.empezarToma(conexion: 1, suscrita: true)
        c.parcial("me quedé pensando")
        c.cortarToma(.silenceCut)
        #expect(c.activity == .idle && c.draft == "me quedé pensando" && c.notice == .silenceCut)
        #expect(c.entries.isEmpty)
    }

    @Test func laTomaEsDeSuConexion() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        _ = c.empezarToma(conexion: 7, suscrita: true)
        c.parcial("algo privado")
        c.conexionPerdida(3)
        #expect(c.activity == .recording)
        c.conexionPerdida(7)
        #expect(c.activity == .idle && c.draft == nil && c.live.isEmpty)
    }

    @Test func laVistaEstaAcotada() {
        var c = ConversacionSimulada()
        _ = c.enviarTexto("primera")
        let conv = c.abierta ?? ""
        for i in 0..<(LimitesConversacion.entradasMax + 5) {
            let id = c.abrirTurno(source: .push, en: conv)
            c.texto(id, "recordatorio \(i)")
            c.cerrar(id, .done)
        }
        #expect(c.entries.count == LimitesConversacion.entradasMax)
        let largo = String(repeating: "x", count: 30 * 1024)
        for _ in 0..<3 {
            let id = c.abrirTurno(source: .push, en: conv)
            c.texto(id, largo)
            c.cerrar(id, .done)
        }
        let bytes = c.entries.reduce(0) { n, e in
            switch e {
            case .message(let m): n + m.text.utf8.count
            case .turn(let t): n + t.reply.utf8.count
            }
        }
        #expect(bytes <= LimitesConversacion.textoVistaMaxBytes)
    }

    // MARK: IPC v7

    @Test func soloAgentesDeLaLista() {
        var c = ConversacionSimulada(ejemplos: true)
        #expect(c.vista.agents == ["main", "cocina"] && c.vista.default_agent == "main")
        #expect(c.nueva(agente: "jardin") == .actionRefused(WireActionRefused(reason: .agentNotAllowed)))
        #expect(c.agenteNueva == nil)
        #expect(c.nueva(agente: "cocina") == .conversationOpened && c.agenteNueva == "cocina")
        _ = c.enviarTexto("hola")
        #expect(c.agenteNueva == nil, "the choice was for that conversation")
    }

    /// «Quitar»: another device's pending message goes; one that already started is quiet.
    @Test func quitarLoPendienteDeCualquiera() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-serie")
        let t = c.abrirTurno(source: .mine, en: "conv-serie")
        let entregado = c.mensaje("¿y mañana?", en: "conv-serie", mio: false, de: "Cocina")
        #expect(!entregado)
        guard case .message(let m)? = c.entries.last, m.state == .pending else { Issue.record("no pending"); return }
        let antes = c.entries.count
        #expect(c.quitar(m.id) == .withdrawn)
        #expect(c.entries.count == antes - 1)
        #expect(c.cerrar(t, .done) == nil, "nothing waits any more")
        _ = c.enviarTexto("ya va")
        guard case .message(let d)? = c.entries.last, d.state == .delivered else { Issue.record("no message"); return }
        let ahora = c.entries
        #expect(c.quitar(d.id) == .withdrawn)
        #expect(c.entries == ahora)
        c.listo = false
        #expect(c.quitar(d.id) == .actionRefused(WireActionRefused(reason: .notReady)))
    }

    /// «Enviar ya»: the running turn ends `interrupted`; what already waited goes first, as in the
    /// gateway (the queue is left as it was), and this one waits behind it.
    @Test func enviarYaCortaElTurno() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-serie")
        let t = c.abrirTurno(source: .mine, en: "conv-serie")
        _ = c.enviarTexto("y pan")
        let r = c.enviarTexto("para ya", interrumpir: true)
        #expect(r.respuesta == .textAccepted && r.siguiente == "y pan" && !r.entregado)
        #expect(c.turno(t)?.outcome == .interrupted)
        guard case .message(let m)? = c.entries.last else { Issue.record("no message"); return }
        #expect(m.text == "para ya" && m.state == .pending)
        // With nothing waiting, it goes at once.
        var d = ConversacionSimulada(ejemplos: true)
        _ = d.abrir("conv-serie")
        let u = d.abrirTurno(source: .mine, en: "conv-serie")
        let s = d.enviarTexto("para ya", interrumpir: true)
        #expect(s.entregado && s.siguiente == nil && d.turno(u)?.outcome == .interrupted)
    }

    @Test func paginasDeLoMasAntiguo() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-serie")
        #expect(!c.vista.has_older)
        _ = c.abrir("conv-compra")
        #expect(c.vista.has_older)
        #expect(c.vista.older_from == "compra-26q")
        // Stateless, like the core: each page is asked with the last one's `next`.
        var paginas: [WireOlderPage] = []
        var antes: String?
        repeat {
            guard case .olderPage(let p) = c.masAntiguos(antes: antes) else { Issue.record("no page"); return }
            paginas.append(p)
            antes = p.next
        } while antes != nil
        #expect(paginas.map(\.entries.count) == [20, 20, 10])
        #expect(paginas.map(\.has_more) == [true, true, false])
        #expect(paginas.allSatisfy { $0.conversation == "conv-compra" })
        // Nothing was consumed: from the view's start again (a relaunched app) is the first page.
        #expect(c.vista.has_older && c.masAntiguos() == .olderPage(paginas[0]))
        // History is never «mine».
        #expect(paginas.flatMap(\.entries).allSatisfy { if case .message(let m) = $0 { !m.mine } else { true } })
        // Oldest first within a page, and each page is older than the one before.
        guard case .message(let primera)? = paginas.last?.entries.first else { Issue.record("no message"); return }
        #expect(primera.text == "Apunta el producto 1")
    }

    @Test func avisosEnEsteMac() {
        var c = ConversacionSimulada()
        #expect(c.vista.notify_device == false)
        #expect(c.avisos(true) == .notifyDeviceSet && c.vista.notify_device == true)
        c.listo = false
        #expect(c.vista.notify_device == nil, "unknown while not connected")
        #expect(c.avisos(false) == .actionRefused(WireActionRefused(reason: .notReady)))
    }

    /// «Escuchar» (v8): loading → playing → nothing; the view echoes the ids sent; one at a time;
    /// it belongs to the connection that asked; refusals like the core's.
    @Test func escucharUnaRespuesta() {
        var c = ConversacionSimulada(ejemplos: true)
        _ = c.abrir("conv-compra")
        let pedida = WireListen(conversation: "conv-compra", turn_id: nil, history_id: "compra-26a")
        #expect(c.escuchar(pedida, conexion: 1) == .listenStarted)
        #expect(c.vista.listen == WireListenView(conversation: "conv-compra", turn_id: nil, history_id: "compra-26a", state: .loading))
        c.sonar()
        #expect(c.vista.listen?.state == .playing)
        // Starting to dictate stops it.
        c.mic = .granted
        #expect(c.empezarToma(conexion: 1, suscrita: true) == .captureStarted)
        #expect(c.vista.listen == nil)
        c.acabarEscucha()
        #expect(c.vista.listen == nil)
        // A message, or a reply that is not there: unavailable (stays until the next request).
        #expect(c.escuchar(WireListen(conversation: "conv-compra", turn_id: nil, history_id: "compra-26q"), conexion: 1) == .listenStarted)
        #expect(c.vista.listen?.state == .unavailable)
        #expect(c.pararEscucha() == .listenStopped && c.vista.listen == nil)
        // The connection that asked goes: so does the listen.
        _ = c.escuchar(pedida, conexion: 2)
        c.conexionPerdida(2)
        #expect(c.vista.listen == nil)
        c.soloLectura = true
        #expect(c.escuchar(pedida, conexion: 1) == .actionRefused(WireActionRefused(reason: .missingScope)))
        c.soloLectura = false
        c.listo = false
        #expect(c.escuchar(pedida, conexion: 1) == .actionRefused(WireActionRefused(reason: .notReady)))
        c.listo = true
        // It belongs to its conversation and plays on when another is opened (or none).
        _ = c.escuchar(pedida, conexion: 1)
        _ = c.abrir("conv-serie")
        #expect(c.vista.id == "conv-serie" && c.vista.listen?.conversation == "conv-compra")
        _ = c.nueva()
        #expect(c.vista.listen?.state == .loading)
        c.sonar()
        #expect(c.vista.listen?.state == .playing)
    }
}

@Suite struct PasosSimuladosTests {
    @Test func unPasoSeColocaUnaVezYGuardaSusTextos() {
        var c = ConversacionSimulada(mic: .granted, transcriber: .up)
        _ = c.enviarTexto("hola")
        let id = c.abrirTurno(source: .mine, en: c.abierta ?? "", por: nil)
        c.texto(id, "Miro")
        c.paso(id, 1, .running, nombre: "exec", entrada: "ls")
        c.texto(id, " y ya")
        c.paso(id, 1, .done, ms: 30, salida: "a b")
        let p = c.turno(id)?.steps
        #expect(p?.count == 1 && p?.first?.at == 4 && p?.first?.state == .done && p?.first?.io == true)
        #expect(c.entradaSalida(id, 1) == .stepIo(WireStepIo(turn: id, step: 1, found: true, detail: nil, input: "ls",
                                                           output: "a b", cut: false)))
        if case .stepIo(let io) = c.entradaSalida(id, 9) { #expect(!io.found) } else { Issue.record("no step_io") }
    }
}

/// The vocabulary (IPC v10): the four requests answer like the core, and what is learned reaches the
/// view as one notice that a second event extends.
@Suite struct VocabularioSimulado {
    @Test func listarAnadirYBorrar() {
        var c = ConversacionSimulada()
        #expect(c.listarVocabulario(.term) == .vocabularyList(WireVocabularyList(kind: .term, entries: [])))
        guard case .vocabularyAdded(let palabra) = c.anadirPalabra("  main  ") else { Issue.record("not added"); return }
        #expect(palabra.term == "main" && palabra.kind == .term && !palabra.learned, "trimmed, by hand")
        // `#expect` wraps its argument in a closure: mutating calls go first, into constants.
        let otraVez = c.anadirPalabra("main")
        #expect(otraVez == .vocabularyAdded(palabra), "already there: the same row")
        guard case .vocabularyAdded(let regla) = c.anadirRegla(from: "mina", to: "main") else { Issue.record("not added"); return }
        #expect(regla.kind == .rule && regla.from == "mina" && regla.to == "main")
        let enConflicto = c.anadirRegla(from: "mina", to: "otra")
        #expect(enConflicto == .vocabularyRefused(WireVocabularyRefused(reason: .conflict)))
        #expect(c.listarVocabulario(.rule) == .vocabularyList(WireVocabularyList(kind: .rule, entries: [regla])))
        let borrada = c.borrarVocabulario(.term, id: palabra.id)
        let yaNoEsta = c.borrarVocabulario(.term, id: palabra.id)
        #expect(borrada == .vocabularyDeleted)
        #expect(yaNoEsta == .vocabularyDeleted, "a row already gone is quiet")
        #expect(c.listarVocabulario(.term) == .vocabularyList(WireVocabularyList(kind: .term, entries: [])))
        #expect(c.listarVocabulario(.rule) == .vocabularyList(WireVocabularyList(kind: .rule, entries: [regla])), "the other list is untouched")
    }

    @Test func limitesYRechazos() {
        var c = ConversacionSimulada()
        let invalido = WireResponse.vocabularyRefused(WireVocabularyRefused(reason: .invalid))
        let vacia = c.anadirPalabra("   ")
        let larga = c.anadirPalabra(String(repeating: "a", count: LimitesConversacion.palabraMaxBytes + 1))
        let reglaVacia = c.anadirRegla(from: "", to: "x")
        let reglaLarga = c.anadirRegla(from: "x", to: String(repeating: "a", count: LimitesConversacion.reglaMaxBytes + 1))
        #expect(vacia == invalido)
        #expect(larga == invalido)
        #expect(reglaVacia == invalido)
        #expect(reglaLarga == invalido)
        c.listo = false
        #expect(c.listarVocabulario(.term) == .vocabularyRefused(WireVocabularyRefused(reason: .notReady)))
        c.listo = true
        c.soloLectura = true
        let soloLectura = c.anadirPalabra("main")
        #expect(soloLectura == .vocabularyRefused(WireVocabularyRefused(reason: .missingScope)))
        #expect(c.listarVocabulario(.term) == .vocabularyList(WireVocabularyList(kind: .term, entries: [])), "reading is allowed")
        c.soloLectura = false
        c.vocabularioRechaza = .unsupported
        #expect(c.listarVocabulario(.rule) == .vocabularyRefused(WireVocabularyRefused(reason: .unsupported)))
        let sinSoporte = c.borrarVocabulario(.term, id: 1)
        #expect(sinSoporte == .vocabularyRefused(WireVocabularyRefused(reason: .unsupported)))
    }

    @Test func loAprendidoLlegaEnLaVistaYUnSegundoEventoSeUne() {
        var c = ConversacionSimulada()
        #expect(c.vista.learned == nil)
        c.aprender("main")
        #expect(c.vista.learned?.seq == 1 && c.vista.learned?.entries.count == 1)
        c.aprender("mina", regla: "main")
        let aviso = c.vista.learned
        #expect(aviso?.seq == 2 && aviso?.entries.count == 2, "a later seq carries the earlier entries too")
        #expect(aviso?.entries.allSatisfy(\.learned) == true)
        #expect(c.palabras.count == 1 && c.reglas.count == 1, "what is learned is in the lists")
        c.olvidarAprendido()
        #expect(c.vista.learned == nil)
    }

    /// What the gateway already has is not learned again; a row that was undone leaves the notice, so a
    /// later event does not bring it back (the core's rule), and an empty notice goes.
    @Test func loDeshechoNoVuelveEnElAviso() {
        // `#expect` wraps its argument in a closure: mutating calls go first, into constants.
        var c = ConversacionSimulada()
        let primera = c.aprender("main")
        let repetida = c.aprender("main")
        #expect(primera)
        #expect(!repetida, "already there: no event")
        #expect(c.vista.learned?.seq == 1 && c.palabras.count == 1)
        let main = c.palabras[0]
        let borrada = c.borrarVocabulario(.term, id: main.id)
        #expect(borrada == .vocabularyDeleted)
        #expect(c.vista.learned == nil, "an empty notice goes")
        let otraVez = c.aprender("main")
        let regla = c.aprender("mina", regla: "main")
        let reglaRepetida = c.aprender("mina", regla: "otra")
        #expect(otraVez, "gone, so it can be learned again")
        #expect(regla)
        #expect(!reglaRepetida, "a rule for those words is already there")
        let nueva = c.palabras[0]
        let borradaNueva = c.borrarVocabulario(.term, id: nueva.id)
        #expect(borradaNueva == .vocabularyDeleted)
        #expect(c.vista.learned?.entries.map(\.kind) == [.rule], "only the rule is left in the notice")
        let otra = c.aprender("otra")
        #expect(otra)
        #expect(c.vista.learned?.entries.count == 2 && c.vista.learned?.entries.contains(nueva) == false)
    }
}
