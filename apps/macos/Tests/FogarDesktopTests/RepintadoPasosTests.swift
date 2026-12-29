import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// The step rows of a streamed turn: the texts they show, the turn they ask about, and (debug builds)
// how many times their bodies really run, on the bench of CuerposTests.

/// `Pasos.duracion` as it was before the format style became static: a `Locale` and a format
/// style built on every call. The oracle for the static one.
private func duracionAntes(_ ms: UInt32) -> String {
    switch ms {
    case ..<1000: "\(ms) ms"
    case ..<60_000: (Double(ms) / 1000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))) + " s"
    default: "\(ms / 60_000) min \(ms % 60_000 / 1000) s"
    }
}

@Suite(.serialized, .sinCompetir) struct RepintadoPasos {
    /// Edges of every branch and of the one-decimal rounding, then a sweep over the first 70 s
    /// (the formatted range is 1-60 s), then values far past it.
    static let milisegundos: [UInt32] = {
        let bordes: [UInt32] = [
            0, 1, 9, 10, 99, 120, 999, 1000, 1001, 1049, 1050, 1051, 1099, 1100, 1400, 1449, 1450, 1451,
            1500, 1949, 1950, 1951, 1999, 2000, 9949, 9950, 9999, 10_000, 10_049, 10_050, 12_345,
            59_899, 59_900, 59_949, 59_950, 59_951, 59_999, 60_000, 60_001, 61_000, 125_000,
            3_599_999, 3_600_000, 86_400_000, UInt32.max,
        ]
        return bordes + Array(stride(from: UInt32(0), to: 70_000, by: 7))
    }()

    @Test func laDuracionSaleIgualQueAntes() {
        var distintas: [UInt32] = []
        for ms in Self.milisegundos where Pasos.duracion(ms) != duracionAntes(ms) { distintas.append(ms) }
        #expect(distintas.isEmpty, "differs from the old formatting at \(distintas.prefix(10))")
        // The strings the step rows show, in Spanish whatever the Mac's language (the locale is
        // pinned to es_ES, the only one the app formats durations in).
        #expect(Pasos.duracion(120) == "120 ms")
        #expect(Pasos.duracion(1000) == "1 s")
        #expect(Pasos.duracion(1400) == "1,4 s")
        #expect(Pasos.duracion(12_300) == "12,3 s")
        #expect(Pasos.duracion(125_000) == "2 min 5 s")
        // Before, each call in 1-60 s built a `Locale` and a format style; now none does (one
        // static style, built once).
        let formateadas = Self.milisegundos.filter { (1000..<60_000).contains($0) }.count
        print("REPINTADO work=duration-locales before=\(formateadas) after=0 calls=\(Self.milisegundos.count)")
    }

    /// The rows get the turn's id and end, never the turn; `step_io` must still name that turn, live
    /// or from history, and nothing is asked for a turn with no id.
    @Test func laFilaPideLaEntradaYSalidaDelMismoTurno() async throws {
        let paso = WireStep(step: 3, name: "exec", state: .done, ms: 5, detail: nil, at: 0, io: true)
        func turno(_ id: String, historia: String? = nil, fin: WireOutcome? = .done) -> WireTurn {
            WireTurn(turn_id: id, source: .mine, by_name: nil, by_self: true, reply: "hola", progress: nil, tool: nil,
                     outcome: fin, error_code: nil, history_id: historia, steps: [paso])
        }
        let registro = Registro()
        let responde = agenteConversacion(registro)
        let agente = try FakeAgent { req in
            guard case .stepIo(let p) = req else { return responde(req) }
            registro.anotar(req)
            return [.stepIo(WireStepIo(turn: p.turn, step: p.step, found: true, detail: nil, input: "ls", output: nil, cut: false))]
        }
        let (link, conv) = try await conectar(agente)
        defer { link.stop() }
        for (t, id) in [(turno("t9", fin: nil), "t9"), (turno("t8", historia: "h8"), "t8"), (turno("", historia: "h9"), "h9")] {
            let g = PasosTurno(turno: t, pasos: [paso])
            #expect(g.idTurno == id && g.fin == t.outcome && g.pasos == [paso])
            #expect(await conv.entradaSalida(g.idTurno, paso: 3)
                == .textos(WireStepIo(turn: id, step: 3, found: true, detail: nil, input: "ls", output: nil, cut: false)))
            #expect(registro.cuantos(.stepIo(WireStepIoRequest(turn: id, step: 3))) == 1)
        }
        let sinId = PasosTurno(turno: turno(""), pasos: [paso])
        #expect(sinId.idTurno.isEmpty)
        #expect(await conv.entradaSalida(sinId.idTurno, paso: 3) == .fallo)
        #expect(registro.cuantos(.stepIo(WireStepIoRequest(turn: "", step: 3))) == 0)
    }

    #if DEBUG
    typealias Escena = RepintadoPorToken
    typealias Banco = CuerposPorPantalla.Banco
    static let tokens = 60
    static let vistasDePasos = ["PasosTurno", "FilaPaso", "HiloPaso", "PasosHechos", "Galon"]
    static let principio = "He mirado la casa.\n\n"

    static func paso(_ n: UInt32, _ e: WireStepState = .done, at: UInt32 = 0) -> WireStep {
        WireStep(step: n, name: "exec", state: e, ms: e == .running ? nil : 120 * n, detail: "ls \(n)", at: at, io: false)
    }

    /// The bench's conversation (as many entries as its patches expect) with steps only in the last
    /// turn: every step body counted is that turn's.
    static func con(_ pasos: [WireStep], reply: String = principio, fin: WireOutcome? = nil) -> WireResponse {
        let historia = Escena.historia().map { e -> WireEntry in
            guard case .turn(let t) = e else { return e }
            return .turn(Escena.turnoDe(t.turn_id, reply: t.reply, acabado: true, pasos: []))
        }
        return .conversation(vista(entradas: historia + [.turn(WireTurn(
            turn_id: "t19", source: .mine, by_name: nil, by_self: true, reply: reply, progress: nil, tool: nil,
            outcome: fin, error_code: nil, history_id: nil, steps: pasos))], activity: fin == nil ? .awaitingReply : .idle))
    }

    /// The chat with `pasos` on screen, settled.
    static func banco(_ pasos: [WireStep]) async throws -> Banco {
        let b = try await Banco(.chat)
        b.link.recibir(con(pasos))
        await b.pintar(.milliseconds(600))
        return b
    }

    static func contar(_ b: Banco, _ suceso: String, _ r: WireResponse) async -> [String: Int] {
        await b.contar(.chat, suceso) {
            b.link.recibir(r)
            await b.pintar(.milliseconds(200))
        }
    }

    @Test func unTrocitoDeTextoNoTocaLosPasos() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let at = UInt32(Self.principio.utf16.count)
        // Before the text, six done in one row; after its first line, one failed and one running.
        let pasos = (1...6).map { Self.paso($0) } + [Self.paso(7, .failed, at: at), Self.paso(8, .running, at: at)]
        let llegan = await Self.contar(b, "pasos_llegan", Self.con(pasos))
        for v in Self.vistasDePasos { #expect(llegan[v, default: 0] > 0, "\(v) is on screen and counted") }

        let trozos = Escena.trocear(String(Escena.respuesta().prefix(1200)), en: Self.tokens)
        let n = await b.contar(.chat, "trocitos_con_pasos") {
            for (i, t) in trozos.enumerated() {
                b.link.recibir(Escena.parche(i + 1, t))
                await b.pintar()
            }
        }
        // The text did arrive and was drawn; the steps were not.
        guard case .turn(let t)? = b.link.vista?.entries.last else { Issue.record("no turn"); return }
        #expect(t.reply == Self.principio + trozos.joined() && t.steps == pasos)
        #expect(n["RespuestaBloques", default: 0] >= Self.tokens * 9 / 10)
        for v in Self.vistasDePasos { #expect(n[v, default: 0] == 0, "\(v) ran on a token") }
    }

    @Test func unPasoNuevoNoRedibujaLosDemas() async throws {
        // A folded run, one failed and one done; then a new one starts.
        let antes = (1...6).map { Self.paso($0) } + [Self.paso(7, .failed), Self.paso(8)]
        let b = try await Self.banco(antes)
        defer { b.cerrar() }
        let n = await Self.contar(b, "paso_nuevo", Self.con(antes + [Self.paso(9, .running)]))
        #expect(n["PasosTurno", default: 0] > 0, "the group did get it")
        #expect(n["FilaPaso"] == 1, "only the new row")
        #expect(n["HiloPaso"] == 1)
        #expect(n["PasosHechos", default: 0] == 0)
    }

    // What a row draws of its state is its sign (`HiloPaso`), whose body only runs when it changes;
    // the words are `Pasos.estado`'s (PasosTests).

    @Test(arguments: [WireStepState.done, .failed]) func unPasoQueAcabaSeActualizaSoloEl(_ acaba: WireStepState) async throws {
        let b = try await Self.banco([Self.paso(1), Self.paso(2), Self.paso(3, .running)])
        defer { b.cerrar() }
        let n = await Self.contar(b, "paso_acaba", Self.con([Self.paso(1), Self.paso(2), Self.paso(3, acaba)]))
        #expect(n["FilaPaso"] == 1)
        #expect(n["HiloPaso"] == 1)
    }

    @Test(arguments: [WireOutcome.cancelled, .interrupted]) func elFinDelTurnoCortaElPasoEnMarcha(_ fin: WireOutcome) async throws {
        let pasos = [Self.paso(1), Self.paso(2, .running)]
        let b = try await Self.banco(pasos)
        defer { b.cerrar() }
        let n = await Self.contar(b, "turno_acaba", Self.con(pasos, fin: fin))
        #expect(n["FilaPaso", default: 0] > 0)
        #expect(n["HiloPaso"] == 1, "the running one, now cut; the done one keeps its sign")
    }

    @Test func elSextoHechoLosPliegaEnUnaFila() async throws {
        let hechos = (1...5).map { Self.paso($0) }
        let b = try await Self.banco(hechos + [Self.paso(6, .running)])
        defer { b.cerrar() }
        let n = await Self.contar(b, "se_pliegan", Self.con(hechos + [Self.paso(6)]))
        #expect(n["PasosHechos"] == 1)
        #expect(n["FilaPaso", default: 0] == 0, "no row of its own is left")
    }

    @Test func esperarUnPermisoCambiaElPasoEnMarcha() async throws {
        let b = try await Self.banco([Self.paso(1), Self.paso(2, .running)])
        defer { b.cerrar() }
        let sucesos: [(String, [WireApproval])] = [("permiso_llega", [CuerposPorPantalla.permiso("p1", "c1")]), ("permiso_se_va", [])]
        for (suceso, items) in sucesos {
            let n = await Self.contar(b, suceso, .approvals(WireApprovals(items: items, can_approve_high: true)))
            #expect(n["HiloPaso"] == 1, "\(suceso): only the running one changes its sign")
        }
    }
    #endif
}
