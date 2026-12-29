import AppKit
import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// While a reply is streamed only the thread and the row that grows are drawn again, and that row
// reads its text once per token.
// - The real views, mounted by the bench of `CuerposTests`: which bodies a token runs, and that
//   what must still change does (a notice, read only, the queue, the end of a turn, another
//   conversation, a take's live text).
// - The Markdown passes: before (`Pasos.piezas` + `leer` on each text piece) and after
//   (`LecturaTurno`).
// - An oracle: `LecturaTurno` gives exactly `Pasos.piezas` + `BloquesMarkdown.leer`, on every
//   Unicode-scalar prefix of a corpus (so CRLF and emoji are split mid-stream too), read fresh
//   and read as a stream through one kept `LecturaTurno`.
// Counts are printed as `REPINTADO batch=d ...` and `CUERPOS ...` so the CI log can be grepped.

@Suite(.serialized, .sinCompetir) struct RepintadoChat {
    typealias Escena = RepintadoPorToken

    // MARK: The old reading

    /// What the growing row drew before batch D (`TurnoVista.body` at 4f3cc6d): `Pasos.piezas`
    /// and `BloquesMarkdown.leer` on each text piece. The oracle.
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

    // MARK: The mounted chat

    #if DEBUG
    typealias Banco = CuerposPorPantalla.Banco

    /// Every view named ran.
    static func corren(_ n: [String: Int], _ vistas: String..., sourceLocation: SourceLocation = #_sourceLocation) {
        for v in vistas { #expect(n[v, default: 0] > 0, "\(v) did not run", sourceLocation: sourceLocation) }
    }

    /// The height the thread is left with: what goes over the box takes it from here.
    static func altoHilo(_ b: Banco) async throws -> CGFloat {
        await b.pintar(.milliseconds(700)) // past the box's animations
        func busca(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(busca) }
        let raiz = try #require(b.ventana.contentView)
        return try #require(busca(raiz).max { $0.frame.width < $1.frame.width }).frame.height
    }

    static let hecha = String(Escena.respuesta().prefix(1200))
    /// The scene's history and its last turn, finished.
    static func acabadas() -> [WireEntry] {
        Escena.historia() + [.turn(Escena.turnoDe("t19", reply: hecha, acabado: true, pasos: [Escena.paso(1, at: 0)]))]
    }

    @Test func cadaTrocitoSoloRedibujaElHiloYLaFilaQueCrece() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let tokens = CuerposPorPantalla.tokens
        let trozos = Escena.trocear(Self.hecha, en: tokens)
        let p0 = MedidasLectura.pasadas
        let n = await b.contar(.chat, "solo_el_hilo") {
            for (i, t) in trozos.enumerated() {
                b.link.recibir(Escena.parche(i + 1, t))
                await b.pintar()
            }
        }
        let pasadas = MedidasLectura.pasadas - p0
        guard case .turn(let t)? = b.conv.vista?.entries.last else { Issue.record("no growing turn"); return }
        #expect(t.reply == Self.hecha, "every patch applied")

        let suyas: Set = ["Hilo", "Entrada", "TurnoVista", "RespuestaBloques",
                          "ProsaBloque", "RespuestaTexto", "BloqueCodigo", "Desplazable", "BotonCopiar"]
        let otras = n.filter { !suyas.contains($0.key) }
        #expect(otras.isEmpty, "a token must not run these: \(otras)")
        // The growing row follows every token, and no other row does (one more would double these).
        for v in ["Hilo", "Entrada", "TurnoVista", "RespuestaBloques"] {
            #expect(n[v, default: 0] >= tokens * 9 / 10, "\(v): \(n[v, default: 0])")
        }
        for v in ["Entrada", "TurnoVista", "RespuestaBloques"] {
            #expect(n[v, default: 0] <= tokens * 11 / 10, "\(v): \(n[v, default: 0])")
        }
        // One Markdown pass each time, not two: the row reads through its `LecturaTurno`.
        #expect((tokens * 9 / 10...tokens * 11 / 10).contains(pasadas), "\(pasadas) passes")
    }

    @Test func elFinDelTurnoLlegaASusVistas() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        b.link.recibir(Escena.parche(1, Self.hecha))
        #expect(b.conv.cancelable && b.conv.resumen.ultimaHecha == nil)
        let n = await b.contar(.chat, "termina") { b.link.recibir(.conversation(vista(entradas: Self.acabadas()))) }
        // The reply is announced, the box offers Send again, and the row its two actions.
        Self.corren(n, "ConversacionView", "BotonDerecho", "Hilo", "TurnoVista", "BotonEscuchar", "BotonCopiar")
        #expect(b.conv.resumen.ultimaHecha == Self.hecha && !b.conv.cancelable)
    }

    @Test func elAvisoYSoloLecturaSalenSobreLaCaja() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let entradas = Self.acabadas()
        b.link.recibir(.conversation(vista(entradas: entradas)))
        let alto = try await Self.altoHilo(b)

        let avisa = await b.contar(.chat, "aviso") { b.link.recibir(.conversation(vista(entradas: entradas, notice: .silenceCut))) }
        Self.corren(avisa, "ConversacionView", "Composicion") // announced, and over the box
        let conAviso = try await Self.altoHilo(b)
        #expect(conAviso < alto - 10, "the notice has its line")

        let calla = await b.contar(.chat, "sin_aviso") { b.link.recibir(.conversation(vista(entradas: entradas))) }
        Self.corren(calla, "Composicion")
        let sinAviso = try await Self.altoHilo(b)
        #expect(abs(sinAviso - alto) < 1, "and leaves it")

        let lee = await b.contar(.chat, "solo_lectura") { b.link.recibir(.conversation(vista(entradas: entradas, soloLectura: true))) }
        Self.corren(lee, "Composicion", "Entrada") // the line, and «Escuchar» goes
        let conLectura = try await Self.altoHilo(b)
        #expect(conLectura < alto - 10, "read only has its line")
    }

    @Test func unMensajeEnColaEntraYSale() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let entradas = Self.acabadas()
        b.link.recibir(.conversation(vista(entradas: entradas)))
        let alto = try await Self.altoHilo(b)

        let entra = await b.contar(.chat, "en_cola") {
            b.link.recibir(.conversation(vista(entradas: entradas + [.message(mensaje("Y la cocina", .pending))])))
        }
        Self.corren(entra, "Composicion", "PanelCaja", "Pendientes", "FilaPendiente", "BotonDerecho")
        #expect(entra["MensajeVista"] == nil, "it waits over the box, not in the thread")
        let conCola = try await Self.altoHilo(b)
        #expect(conCola < alto - 10, "the queue is over the box")

        let sale = await b.contar(.chat, "entregado") {
            b.link.recibir(.conversation(vista(entradas: entradas + [.message(mensaje("Y la cocina"))])))
        }
        Self.corren(sale, "Composicion", "PanelCaja", "BotonDerecho", "Hilo", "MensajeVista")
        let sinCola = try await Self.altoHilo(b)
        #expect(abs(sinCola - alto) < 1, "the queue is gone")
    }

    @Test func otraConversacionYUnaNueva() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let otra = await b.contar(.chat, "otra") {
            b.link.recibir(.conversation(vista(entradas: [.message(mensaje("Hola desde otro"))], id: "c2")))
        }
        // Its name on top, its messages, and its own text in the box.
        Self.corren(otra, "ConversacionView", "CabeceraChat", "Hilo", "MensajeVista", "CampoTexto")
        #expect(b.conv.cabecera?.id == "c2")
        let nueva = await b.contar(.chat, "nueva") { b.link.recibir(.conversation(vista(id: nil))) }
        Self.corren(nueva, "ConversacionView", "CabeceraChat", "ElegirAgente")
        #expect(b.conv.sinEmpezar)
    }

    @Test func laTomaSigueLoQueSeOye() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let empieza = await b.contar(.chat, "toma") {
            b.conv.grabar()
            _ = await esperar { b.conv.toma == .abierta && b.conv.grabando }
        }
        Self.corren(empieza, "Composicion", "TomaVista", "SalidasDeLaToma")
        #expect(b.conv.toma == .abierta && b.conv.grabando)

        let entradas = Self.acabadas()
        b.link.recibir(.conversation(vista(entradas: entradas, activity: .recording)))
        await b.pintar(.milliseconds(700))
        let palabras = "enciende la luz del salón y apaga la de la cocina".split(separator: " ")
        let oye = await b.contar(.chat, "parcial") {
            for k in palabras.indices {
                b.link.recibir(.conversation(vista(entradas: entradas, activity: .recording, live: palabras[...k].joined(separator: " "))))
                await b.pintar()
            }
        }
        #expect(b.conv.enDirecto == palabras.joined(separator: " "))
        #expect(oye["TomaVista", default: 0] >= palabras.count * 9 / 10)
        for v in ["ConversacionView", "CabeceraChat", "Composicion", "BotonDerecho", "SalidasDeLaToma"] {
            #expect(oye[v] == nil, "\(v): \(oye[v, default: 0])")
        }
    }
    #endif

    // MARK: Passes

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
        // A step at the start (tools first, then the answer): one pass instead of two.
        let alPrincipio = Self.leerComoStream([Escena.paso(1, at: 0)], nombre: "at0")
        #expect(alPrincipio.antes == 2 * Escena.tokens && alPrincipio.despues == Escena.tokens)
        #expect(alPrincipio.bytesDespues * 2 == alPrincipio.bytesAntes)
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

    /// The thread's rows are by position: a row's `LecturaTurno` may go on with another turn's text.
    @Test func laLecturaQuePasaAOtroTurnoDaLoMismo() {
        let lectura = LecturaTurno()
        for _ in 1...2 {
            for (nombre, texto) in Self.corpus {
                for (disposicion, pasos) in Self.disposiciones(texto.utf16.count) {
                    #expect(lectura.leer(texto, pasos) == Self.oraculo(texto, pasos), "\(nombre)/\(disposicion)")
                }
            }
        }
    }
}
