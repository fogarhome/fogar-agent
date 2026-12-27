import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// Batch B of the H5 UI work (`informes/agent/zonas/H5-refuta.md`, §4): the step rows of a
// streamed turn. Counted without UI; every count is printed as `REPINTADO …` so the CI log can be
// grepped next to RepintadoTests'.

/// `Pasos.duracion` as it was before the format style became static: a `Locale` and a format
/// style built on every call. The oracle for the static one.
private func duracionAntes(_ ms: UInt32) -> String {
    switch ms {
    case ..<1000: "\(ms) ms"
    case ..<60_000: (Double(ms) / 1000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))) + " s"
    default: "\(ms / 60_000) min \(ms % 60_000 / 1000) s"
    }
}

@Suite(.sinCompetir) struct RepintadoPasos {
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

    static let tokens = 400

    /// A reply of a few KB with line breaks, so a step's cut moves as it grows.
    static func respuesta() -> String {
        (1...40).map { n in
            "Miré la habitación \(n): la luz sigue encendida y la temperatura es de 21,5 °C.\n\n"
        }.joined()
    }

    /// The reply cut into `n` pieces by characters (never inside one), none empty.
    static func trocear(_ s: String, en n: Int) -> [String] {
        let letras = Array(s)
        return (0..<n).map { k in String(letras[(k * letras.count / n)..<((k + 1) * letras.count / n)]) }
    }

    static func turno(id: String, historia: String? = nil, reply: String, acabado: Bool, pasos: [WireStep]) -> WireTurn {
        WireTurn(turn_id: id, source: .mine, by_name: nil, by_self: true, reply: reply, progress: nil, tool: nil,
                 outcome: acabado ? .done : nil, error_code: nil, history_id: historia, steps: pasos)
    }

    /// What each step row of `t` is handed, by step, following the thread's own path:
    /// `TurnoVista` cuts the reply (`Pasos.piezas`), builds `PasosTurno(turno:pasos:)` per group,
    /// and that builds one row per step from its fields.
    static func entradas(_ t: WireTurn) -> [UInt32: EntradasPaso] {
        var salida: [UInt32: EntradasPaso] = [:]
        for case .pasos(let grupo) in Pasos.piezas(t.reply, t.steps) {
            let pasos = PasosTurno(turno: t, pasos: grupo)
            for p in pasos.pasos {
                salida[p.step] = EntradasPaso(idTurno: pasos.idTurno, acabado: pasos.acabado, paso: p)
            }
        }
        return salida
    }

    /// One frame of the agent: a token appended to the reply, or a change that is not text.
    enum Trama { case token(String), pasoAcaba, turnoAcaba }

    @Test func unaFilaDePasoNoCambiaMientrasCreceLaRespuesta() {
        let piezas = Self.trocear(Self.respuesta(), en: Self.tokens)
        let hecho = WireStep(step: 1, name: "buscar_entidades", state: .done, ms: 420, detail: "luces", at: 0, io: true)
        let enCurso = WireStep(step: 2, name: "llamar_servicio", state: .running, ms: nil, detail: nil, at: 40, io: true)
        let acabado = WireStep(step: 2, name: "llamar_servicio", state: .done, ms: 1400, detail: nil, at: 40, io: true)
        // The second step finishes halfway, in a frame of its own; the turn finishes at the end.
        var tramas = piezas.map(Trama.token)
        tramas.insert(.pasoAcaba, at: Self.tokens / 2)
        tramas.append(.turnoAcaba)

        var reply = ""
        var pasos = [hecho, enCurso]
        var fin = false
        var t = Self.turno(id: "t1", reply: reply, acabado: fin, pasos: pasos)
        var antes = Self.entradas(t)
        var turnoAntes = t
        // Changes of a row's inputs, by step: on token frames, and on every frame.
        var porToken: [UInt32: Int] = [1: 0, 2: 0]
        var total: [UInt32: Int] = [1: 0, 2: 0]
        // Before: a row was handed the whole turn, so its inputs changed whenever the turn did.
        var totalAntes = 0
        var duracionesAntes = 0
        var duraciones = 0
        for trama in tramas {
            switch trama {
            case .token(let s): reply += s
            case .pasoAcaba: pasos = [hecho, acabado]
            case .turnoAcaba: fin = true
            }
            t = Self.turno(id: "t1", reply: reply, acabado: fin, pasos: pasos)
            let ahora = Self.entradas(t)
            #expect(ahora.count == 2, "every step has its row")
            if t != turnoAntes {
                totalAntes += 1
                duracionesAntes += pasos.filter { $0.ms != nil }.count
            }
            for (paso, e) in ahora where antes[paso] != e {
                total[paso, default: 0] += 1
                if case .token = trama { porToken[paso, default: 0] += 1 }
                if e.paso.ms != nil { duraciones += 1 }
            }
            antes = ahora
            turnoAntes = t
        }
        #expect(reply == Self.respuesta())

        // Unchanged while the reply grows; changed exactly when the step or the turn's end does.
        #expect(porToken[1] == 0)
        #expect(porToken[2] == 0)
        #expect(total[1] == 1, "only the turn's end, through `acabado`")
        #expect(total[2] == 2, "its own change, then the turn's end")
        #expect(totalAntes == tramas.count, "the whole turn changed on every frame")

        // What the rows draw stays what they drew from the whole turn.
        let alFinal = Self.entradas(t)
        for p in t.steps {
            #expect(alFinal[p.step] == EntradasPaso(turno: t, paso: p))
            #expect(alFinal[p.step]?.acabado == (t.outcome != nil))
            #expect(alFinal[p.step]?.idTurno == Pasos.turno(t))
        }

        for paso in [UInt32(1), 2] {
            print("REPINTADO work=step-row-inputs step=\(paso) before=\(totalAntes) after=\(total[paso] ?? 0) after_on_tokens=\(porToken[paso] ?? 0) tokens=\(Self.tokens) frames=\(tramas.count)")
        }
        print("REPINTADO work=step-row-durations before=\(duracionesAntes) after=\(duraciones) tokens=\(Self.tokens) frames=\(tramas.count)")
    }

    /// The row asks `step_io` with a turn rebuilt from its id: `Conversacion.entradaSalida` reads
    /// only `Pasos.turno(_:)` of it, which must name the same turn as the original, live or from
    /// history.
    @Test func laFilaPideLaEntradaYSalidaDelMismoTurno() {
        let paso = WireStep(step: 3, name: "exec", state: .done, ms: 5, detail: nil, at: 0, io: true)
        let turnos = [
            Self.turno(id: "t9", reply: "hola", acabado: false, pasos: [paso]),
            Self.turno(id: "t9", historia: "h9", reply: "hola", acabado: true, pasos: [paso]),
            Self.turno(id: "", historia: "h9", reply: "hola", acabado: true, pasos: [paso]),
            Self.turno(id: "", reply: "hola", acabado: true, pasos: [paso]),
        ]
        for t in turnos {
            let e = EntradasPaso(turno: t, paso: paso)
            #expect(Pasos.turno(e.turnoParaPedir) == Pasos.turno(t))
            let g = PasosTurno(turno: t, pasos: [paso])
            #expect(g.idTurno == Pasos.turno(t) && g.acabado == (t.outcome != nil) && g.pasos == [paso])
        }
    }
}
