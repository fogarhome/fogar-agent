import FogarWire
import Testing
@testable import FogarDesktop

private func paso(_ n: UInt32, at: UInt32, _ state: WireStepState = .done) -> WireStep {
    WireStep(step: n, name: "exec", state: state, ms: nil, detail: nil, at: at, io: false)
}

@Suite struct PasosTests {
    @Test func losPasosSePleganDondeOcurrieron() {
        let r = Pasos.piezas("Miro.\nHecho.", [paso(1, at: 0), paso(2, at: 6), paso(3, at: 6)])
        #expect(r == [.pasos([paso(1, at: 0)]), .texto("Miro.\n"), .pasos([paso(2, at: 6), paso(3, at: 6)]), .texto("Hecho.")])
        #expect(Pasos.piezas("hola", []) == [.texto("hola")])
        #expect(Pasos.piezas("", []).isEmpty)
    }

    @Test func unAtFueraDelTextoOEnMedioDeUnCaracterNoRompeNada() {
        // Past the end: after the text. Inside 👋 (2 UTF-16 units): before it, never a broken character.
        #expect(Pasos.piezas("ab", [paso(1, at: 99)]) == [.texto("ab"), .pasos([paso(1, at: 99)])])
        #expect(Pasos.piezas("\na👋b", [paso(1, at: 3)]) == [.texto("\na👋b"), .pasos([paso(1, at: 3)])])
        // Out of order: grouped by place, text kept whole.
        let r = Pasos.piezas("x\ny", [paso(2, at: 3), paso(1, at: 2)])
        #expect(r == [.texto("x\n"), .pasos([paso(1, at: 2)]), .texto("y"), .pasos([paso(2, at: 3)])])
    }

    @Test func nuncaCortaUnaLineaNiUnaVallaDeCodigo() {
        // Mid-line (a link): after the line. Inside a fence: after its closing line.
        let enlace = "Mira [esto](https://a.es) ya\nFin"
        #expect(Pasos.piezas(enlace, [paso(1, at: 8)])
            == [.texto("Mira [esto](https://a.es) ya\n"), .pasos([paso(1, at: 8)]), .texto("Fin")])
        let codigo = "Antes\n```\nls\n```\nDespués"
        #expect(Pasos.piezas(codigo, [paso(1, at: 11)])
            == [.texto("Antes\n```\nls\n```\n"), .pasos([paso(1, at: 11)]), .texto("Después")])
        // Two steps that snap to the same line: one piece of text, then both.
        #expect(Pasos.piezas("abc\nd", [paso(1, at: 1), paso(2, at: 2)])
            == [.texto("abc\n"), .pasos([paso(1, at: 1), paso(2, at: 2)]), .texto("d")])
    }

    @Test func masDeCincoHechosSeguidosSePlieganYUnFalloNunca() {
        let hechos = (1...6).map { paso($0, at: 0) }
        #expect(Pasos.filas(hechos) == [hechos])
        #expect(Pasos.filas(Array(hechos.prefix(5))).count == 5)
        let conFallo = hechos + [paso(7, at: 0, .failed), paso(8, at: 0), paso(9, at: 0, .running)]
        #expect(Pasos.filas(conFallo).map(\.count) == [6, 1, 1, 1])
        #expect(Pasos.filas([]).isEmpty)
    }

    @Test func estadoNombreYDuracion() {
        #expect(Pasos.estado(paso(1, at: 0, .running), fin: .done) == "sin terminar")
        #expect(Pasos.estado(paso(1, at: 0, .running), fin: .cancelled) == "cancelado")
        #expect(Pasos.estado(paso(1, at: 0, .running), fin: .interrupted) == "cortado")
        #expect(Pasos.estado(paso(1, at: 0, .running), fin: nil) == "en marcha")
        let raro = WireStep(step: 1, name: "rm -rf\u{202E}", state: .done, ms: nil, detail: nil, at: 0, io: false)
        #expect(Pasos.nombre(raro) == "Herramienta")
        #expect(Pasos.duracion(120) == "120 ms")
        #expect(Pasos.duracion(1400) == "1,4 s")
        #expect(Pasos.duracion(125_000) == "2 min 5 s")
    }
}

@Suite struct PasosEspaciosTests {
    @Test func sinPiezasEnBlancoYUnTurnoSeNombraPorSuEjecucion() {
        #expect(Pasos.piezas("\n\nHola", [paso(1, at: 0), paso(2, at: 2)])
            == [.pasos([paso(1, at: 0), paso(2, at: 2)]), .texto("Hola")])
        let vivo = WireTurn(turn_id: "t-1", source: .mine, by_name: nil, by_self: true, reply: "", progress: nil,
                            tool: nil, outcome: nil, error_code: nil, history_id: "h-1", steps: [])
        let pasado = WireTurn(turn_id: "", source: .mine, by_name: nil, by_self: true, reply: "", progress: nil,
                              tool: nil, outcome: .done, error_code: nil, history_id: "h-2", steps: [])
        #expect(Pasos.turno(vivo) == "t-1" && Pasos.turno(pasado) == "h-2")
    }
}
