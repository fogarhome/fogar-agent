import FogarWire
import Foundation
import Observation
import Testing
@testable import FogarDesktop

// H5 batch D: the conversation section stops following the tokens outside the thread, and a
// turn's reply is read once per drawing instead of twice.
// - A budget, on a LIVE link (offline, most helpers stop at `link.enlace` and never read the
//   view): over the 400 tokens of `RepintadoPorToken`, the bodies of ConversacionView, the box
//   and its parts are invalidated at most once, while the thread and the growing row follow every
//   token. Each reader replays the observed reads of one body as ConversacionView.swift has them
//   now (file:line in its comment).
// - The Markdown passes the growing row makes per token: before (`Pasos.piezas` + `leer` on each
//   text piece) and after (`LecturaTurno`).
// - An oracle: `LecturaTurno` gives exactly `Pasos.piezas` + `BloquesMarkdown.leer`, on every
//   Unicode-scalar prefix of a corpus (so CRLF and emoji are split mid-stream too), read fresh
//   and read as a stream through one kept `LecturaTurno`.
// Counts are printed as `REPINTADO batch=d ...` so the CI log can be grepped.

@Suite(.serialized, .sinCompetir) struct RepintadoHilo {
    typealias Escena = RepintadoPorToken

    // MARK: Mirrors

    /// `Composicion.lineaArriba` (ConversacionView.swift:706-712), as it reads now.
    static func lineaArriba(_ conv: Conversacion, listo: Bool) -> String? {
        if let a = conv.aviso { return a }
        if conv.vivo, conv.cabecera?.read_only == true { return Textos.soloLectura }
        if conv.vivo, let n = conv.cabecera?.notice { return Textos.aviso(n) }
        return Textos.enlace(conv.link.enlace, listo: listo)
    }

    /// What the growing row drew before batch D (ConversacionView.swift, `TurnoVista.body` at
    /// 4f3cc6d:486,494): `Pasos.piezas` and `BloquesMarkdown.leer` on each text piece. The oracle.
    static func oraculo(_ reply: String, _ pasos: [WireStep]) -> [PiezaLeida] {
        Pasos.piezas(reply, pasos).map { p -> PiezaLeida in
            switch p {
            case .texto(let s): .texto(s, BloquesMarkdown.leer(s))
            case .pasos(let g): .pasos(g)
            }
        }
    }

    /// The passes and bytes that old drawing read: one whole-reply pass inside `Pasos.piezas`
    /// when there are steps (Pasos.swift:32), then one per text piece.
    static func lecturasAntes(_ reply: String, _ pasos: [WireStep]) -> (pasadas: Int, bytes: Int) {
        var pasadas = 0
        var bytes = 0
        if !pasos.isEmpty {
            pasadas += 1
            bytes += reply.utf8.count
        }
        for case .texto(let s) in Pasos.piezas(reply, pasos) {
            pasadas += 1
            bytes += s.utf8.count
        }
        return (pasadas, bytes)
    }

    // MARK: Budget

    @Test func soloElHiloYLaFilaQueCreceSiguenLosTokens() async throws {
        let respuesta = Escena.respuesta()
        let tokens = Escena.trocear(respuesta, en: Escena.tokens)
        let historia = Escena.historia()
        let base = Escena.conversacion(reply: "")
        let hecho = WireEntry.turn(Escena.turnoDe("t19", reply: respuesta, acabado: true, pasos: [Escena.paso(1, at: 0)]))
        let fin = vista(entradas: historia + [hecho], activity: .idle)
        let conAviso = vista(entradas: fin.entries, activity: .idle, notice: .silenceCut)
        let conPendiente = vista(entradas: fin.entries + [.message(mensaje("Y la cocina", .pending))], activity: .idle,
                                 notice: .silenceCut)
        #expect(base.entries.count == Escena.entradas)

        let lista = (1...30).map { resumen("c\($0)", "Conversación \($0)") }
        let agent = try FakeAgent(agenteConversacion(Registro(), inicial: base, lista: lista))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == base && link.lista.count == lista.count })
        #expect(conv.vivo, "the budget means nothing on a link that is not live")
        let bandeja = Bandeja(link: link)
        let agente = AgentLink()
        // The patches are numbered from this whole view. From here to the end nothing awaits, so
        // no other frame of the fake agent gets in between.
        link.recibir(.conversation(base))

        var lectores: [LectorRepintado] = [
            // ConversacionView.swift:22, :50, :54, :56, :59, :63, :66, :74 and :77-81: the section's
            // own body (`Hilo()` at :85 takes nothing from it).
            LectorRepintado("conversacion-view") {
                _ = conv.cuenta
                _ = conv.cabecera?.id
                _ = conv.borradorNuevo
                _ = conv.caja
                _ = conv.grabando && conv.enToma
                _ = conv.cabecera?.notice
                _ = conv.aviso
                _ = agente.state.status?.phase == .ready
            },
            // ConversacionView.swift:614-615, :649, :656, :675-677, :690-692 and :706-712
            // (`lineaArriba`): `Composicion.body`, the box around the field.
            LectorRepintado("composicion") {
                let listo = agente.state.status?.phase == .ready
                let micro = conv.estadoMicro(listo: listo)
                let enToma = conv.enToma
                _ = Self.lineaArriba(conv, listo: listo)
                _ = conv.grabando && conv.enToma
                _ = conv.resumen.pendientes.isEmpty
                if !enToma { _ = conv.transcribiendo }
                if micro == .pedirPermiso { _ = conv.pidiendoPermiso }
            },
            // ConversacionView.swift:104: `PermisosDeLaConversacion`.
            LectorRepintado("permisos-conversacion") {
                _ = bandeja.de(conversacion: conv.cabecera?.id)
            },
            // ConversacionView.swift:377 and, per message, :429-433: `Pendientes` and its rows.
            LectorRepintado("pendientes") {
                for m in conv.resumen.pendientes {
                    _ = conv.quitando.contains(m.id)
                    _ = conv.reenvios[m.id] != nil
                    _ = conv.vivo
                    _ = conv.puedeEnviarYa(pendiente: m)
                }
            },
            // ConversacionView.swift:746-770: `BotonDerecho`.
            LectorRepintado("boton-derecho") {
                if conv.cancelable {
                    if conv.puedeEnviarYa { _ = conv.enviando }
                } else {
                    _ = conv.enviando
                    _ = conv.puedeEnviar
                }
                _ = conv.cancelable
            },
            // ConversacionView.swift:783-784: `TomaVista` (only on screen during a take).
            LectorRepintado("toma-vista") {
                if conv.grabando { _ = conv.enDirecto }
            },
            // ConversacionView.swift:722 and :731: `CampoTexto`.
            LectorRepintado("campo-texto") {
                _ = conv.texto
                _ = conv.caja
            },
            // Still per token, by design. ConversacionView.swift:150-160 (the view, `anteriores` and
            // the finished reply), :173-184, :226 and :252-254 for each row: `Hilo.body`.
            LectorRepintado("hilo") {
                let todas = conv.vista?.entries ?? []
                _ = conv.anteriores
                _ = Hilo.ultimaRespuesta(conv.vista)
                if conv.hayMasAntiguos {
                    _ = conv.cargandoAntiguos
                    _ = conv.claveAntiguos
                }
                _ = conv.anclaPagina
                for i in todas.indices where !Conversacion.esPendiente(todas[i]) { _ = Escena.fila(conv, en: i) }
            },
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

        var filaCreciente = Escena.fila(conv, en: Escena.creciente)
        var cambiosCreciente = 0
        var porToken = [Int](repeating: 0, count: lectores.count)
        // The growing row's reading, kept across its drawings as its `@State` is.
        let lectura = LecturaTurno()
        var pasadasAntes = 0
        var bytesAntes = 0
        var pasadasDespues = 0
        var bytesDespues = 0
        var iguales = 0
        for (n, token) in tokens.enumerated() {
            let d = paso(Escena.parche(n + 1, token))
            for i in porToken.indices { porToken[i] += d[i] }
            let creciente = Escena.fila(conv, en: Escena.creciente)
            if creciente != filaCreciente { cambiosCreciente += 1 }
            filaCreciente = creciente
            // The row's body runs once per change of its inputs: what it reads then.
            guard case .turn(let t)? = creciente?.entrada else { continue }
            let antes = Self.lecturasAntes(t.reply, t.steps)
            pasadasAntes += antes.pasadas
            bytesAntes += antes.bytes
            let (p0, b0) = (MedidasLectura.pasadas, MedidasLectura.bytes)
            let piezas = lectura.leer(t.reply, t.steps)
            pasadasDespues += MedidasLectura.pasadas - p0
            bytesDespues += MedidasLectura.bytes - b0
            if piezas == Self.oraculo(t.reply, t.steps) { iguales += 1 }
        }

        // The turn ends, a notice comes, then a message waits.
        let alTerminar = paso(.conversation(fin))
        let alAvisar = paso(.conversation(conAviso))
        let alEsperar = paso(.conversation(conPendiente))
        #expect(conv.resumen.pendientes.count == 1)

        for (i, l) in lectores.enumerated() {
            print("REPINTADO batch=d reader=\(l.nombre) invalidations=\(porToken[i]) tokens=\(tokens.count) "
                + "turn_end=\(alTerminar[i]) notice=\(alAvisar[i]) pending=\(alEsperar[i])")
        }
        print("REPINTADO batch=d reader=row-growing invalidations=\(cambiosCreciente) tokens=\(tokens.count)")
        print("REPINTADO batch=d work=markdown-passes-growing-row before=\(pasadasAntes) after=\(pasadasDespues) "
            + "bytes_before=\(bytesAntes) bytes_after=\(bytesDespues) tokens=\(tokens.count) steps=at0")

        // The budget: the section, the box and its parts no longer follow the tokens.
        for (i, l) in lectores.enumerated() where l.nombre != "hilo" {
            #expect(porToken[i] <= 1, "\(l.nombre): \(porToken[i]) invalidations over \(tokens.count) tokens")
        }
        // What must still follow them does.
        #expect(porToken[indice("hilo")] == tokens.count)
        #expect(cambiosCreciente == tokens.count)
        // A real change still reaches its readers, once.
        #expect(alTerminar[indice("hilo")] == 1, "the finished reply")
        #expect(alTerminar[indice("boton-derecho")] == 1, "nothing to cancel any more")
        #expect(alAvisar[indice("conversacion-view")] == 1, "the notice is announced")
        #expect(alAvisar[indice("composicion")] == 1, "the notice goes over the box")
        #expect(alEsperar[indice("pendientes")] == 1, "the waiting message is listed")
        #expect(alEsperar[indice("composicion")] == 1, "the queue's animation value")
        // One pass per token instead of two (the turn's only step is at its start), same pieces.
        #expect(iguales == tokens.count)
        #expect(pasadasAntes == 2 * tokens.count)
        #expect(pasadasDespues == tokens.count)
        #expect(bytesDespues * 2 == bytesAntes)
        #expect(link.vista == conPendiente)
        withExtendedLifetime(agent) {}
    }

    // MARK: Passes for other turns

    /// The 400 prefixes of the scene's reply, read through one kept `LecturaTurno` with `pasos`.
    static func leerComoStream(_ pasos: [WireStep], nombre: String) -> (antes: Int, despues: Int, bytesAntes: Int, bytesDespues: Int) {
        let tokens = Escena.trocear(Escena.respuesta(), en: Escena.tokens)
        let lectura = LecturaTurno()
        var reply = ""
        var r = (antes: 0, despues: 0, bytesAntes: 0, bytesDespues: 0)
        var iguales = 0
        for token in tokens {
            reply += token
            let antes = lecturasAntes(reply, pasos)
            r.antes += antes.pasadas
            r.bytesAntes += antes.bytes
            let (p0, b0) = (MedidasLectura.pasadas, MedidasLectura.bytes)
            let piezas = lectura.leer(reply, pasos)
            r.despues += MedidasLectura.pasadas - p0
            r.bytesDespues += MedidasLectura.bytes - b0
            if piezas == oraculo(reply, pasos) { iguales += 1 }
        }
        print("REPINTADO batch=d work=markdown-passes steps=\(nombre) before=\(r.antes) after=\(r.despues) "
            + "bytes_before=\(r.bytesAntes) bytes_after=\(r.bytesDespues) tokens=\(tokens.count)")
        #expect(iguales == tokens.count, "\(nombre): same pieces and blocks")
        #expect(r.despues <= r.antes && r.bytesDespues <= r.bytesAntes, "\(nombre): never more reading")
        return r
    }

    @Test func lecturasDeOtrosTurnos() {
        let largo = UInt32(Escena.respuesta().utf16.count)
        // No steps: one pass before and after.
        let sinPasos = Self.leerComoStream([], nombre: "none")
        #expect(sinPasos.antes == Escena.tokens && sinPasos.despues == Escena.tokens)
        // A step a third of the way in: once the reply passes it, the text before it is kept and
        // only the whole-reply pass and the growing piece are read.
        let enMedio = Self.leerComoStream([Escena.paso(1, at: largo / 3)], nombre: "mid")
        #expect(enMedio.bytesDespues < enMedio.bytesAntes)
        // Steps at the start and in the middle.
        let ambos = Self.leerComoStream([Escena.paso(1, at: 0), Escena.paso(2, at: largo / 2)], nombre: "start-and-mid")
        #expect(ambos.bytesDespues < ambos.bytesAntes)

        // The row drawn again with the same reply (an «Escuchar» state, say): nothing is read.
        let lectura = LecturaTurno()
        let reply = Escena.respuesta()
        let pasos = [Escena.paso(1, at: 0)]
        _ = lectura.leer(reply, pasos)
        let p0 = MedidasLectura.pasadas
        let otra = lectura.leer(reply, pasos)
        print("REPINTADO batch=d work=markdown-passes-same-reply after=\(MedidasLectura.pasadas - p0)")
        #expect(MedidasLectura.pasadas == p0)
        #expect(otra == Self.oraculo(reply, pasos))
    }

    // MARK: Oracle

    static let corpus: [(String, String)] = [
        ("paragraphs", "# Título\n\nUna línea\ny otra seguida.\n\n\nOtro párrafo con **negrita** y [un enlace](https://fogar.example).\n\n---\n\n## Hecho ##\nFin.\n"),
        ("lists", "Pasos:\n\n1. Primero\n2) Segundo\n   sigue el segundo\n   - anidado\n      - más dentro\n  * un espacio de más\n- otro\n\nTexto entre listas.\n- nueva lista\n+ y más\n"),
        ("code", "Mira esto:\n\n```swift\nlet a = 1\n\n// una línea en blanco arriba\n```\nDespués del código.\n\n  ~~~~ yaml\n  clave: valor\n  ~~~~\n\n```\nsin cerrar\ny sigue\n"),
        ("table", "Antes\n| Nombre | Valor |\n|:--|--:|\n| luz | 🔥 |\n| puerta | a \\| b |\n| sola |\nFin de la tabla\n\n|no|\n|es tabla|\n"),
        ("quotes", "> Una cita\n> > dentro de otra\n>\n> - con lista\n> ```\n> código citado\n> ```\nFuera.\n"),
        ("crlf-emoji", "Hola 👋🏽 familia 👨‍👩‍👧\r\n\r\n- uno\r\n- dos 🇪🇸\r\n\r\n```\r\ncódigo\r\n```\r\n| a | b |\r\n|---|---|\r\n| é | ü |\r\nAdiós\r\n"),
    ]

    static func pasos(_ ats: [UInt32]) -> [WireStep] {
        ats.enumerated().map { i, at in Escena.paso(UInt32(i + 1), at: at) }
    }

    /// Step layouts for a reply of `largo` UTF-16 units: none, at the start, in the middle, several
    /// (two on one place, one past the end), and at a quarter and three quarters.
    static func disposiciones(_ largo: Int) -> [(String, [WireStep])] {
        let l = UInt32(largo)
        return [
            ("none", []),
            ("start", pasos([0])),
            ("mid", pasos([l / 2])),
            ("many", pasos([0, l / 3, l / 3, 10_000])),
            ("quarters", pasos([l / 4, 3 * l / 4])),
        ]
    }

    @Test func lasPiezasSonLasDeSiempreEnCadaPrefijo() {
        var total = 0
        var fallos = 0
        for (nombre, texto) in Self.corpus {
            let escalares = Array(texto.unicodeScalars)
            for (disposicion, pasos) in Self.disposiciones(texto.utf16.count) {
                let lectura = LecturaTurno()
                var u = String.UnicodeScalarView()
                var iguales = true
                for k in 0...escalares.count {
                    if k > 0 { u.append(escalares[k - 1]) }
                    let prefijo = String(u)
                    let esperado = Self.oraculo(prefijo, pasos)
                    let fresco = LecturaTurno.piezas(prefijo, pasos)
                    let seguido = lectura.leer(prefijo, pasos)
                    total += 1
                    if fresco != esperado || seguido != esperado {
                        iguales = false
                        fallos += 1
                        Issue.record("\(nombre)/\(disposicion) prefix \(k): \(prefijo.debugDescription)")
                    }
                }
                print("REPINTADO batch=d equivalence corpus=\(nombre) steps=\(disposicion) prefixes=\(escalares.count + 1) equal=\(iguales)")
            }
        }
        print("REPINTADO batch=d equivalence total=\(total) failures=\(fallos)")
        #expect(fallos == 0)
    }
}
