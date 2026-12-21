import FogarWire
import Testing
@testable import FogarDesktop

private func paso(_ n: UInt32, at: UInt32, _ state: WireStepState = .done) -> WireStep {
    WireStep(step: n, name: "exec", state: state, ms: nil, detail: nil, at: at, io: false)
}

@Suite struct PasosTests {
    @Test func losPasosSePleganDondeOcurrieron() {
        let r = Pasos.piezas("Miro. Hecho.", [paso(1, at: 0), paso(2, at: 6), paso(3, at: 6)])
        #expect(r == [.pasos([paso(1, at: 0)]), .texto("Miro. "), .pasos([paso(2, at: 6), paso(3, at: 6)]), .texto("Hecho.")])
        #expect(Pasos.piezas("hola", []) == [.texto("hola")])
        #expect(Pasos.piezas("", []).isEmpty)
    }

    @Test func unAtFueraDelTextoOEnMedioDeUnCaracterNoRompeNada() {
        // Past the end: after the text. Inside 👋 (2 UTF-16 units): before it, never a broken character.
        #expect(Pasos.piezas("ab", [paso(1, at: 99)]) == [.texto("ab"), .pasos([paso(1, at: 99)])])
        #expect(Pasos.piezas("a👋b", [paso(1, at: 2)]) == [.texto("a"), .pasos([paso(1, at: 2)]), .texto("👋b")])
        // Out of order: grouped by place, text kept whole.
        let r = Pasos.piezas("xy", [paso(2, at: 2), paso(1, at: 1)])
        #expect(r == [.texto("x"), .pasos([paso(1, at: 1)]), .texto("y"), .pasos([paso(2, at: 2)])])
    }

    @Test func estadoNombreYDuracion() {
        #expect(Pasos.estado(paso(1, at: 0, .running), turnoAcabado: true) == "sin terminar")
        #expect(Pasos.estado(paso(1, at: 0, .running), turnoAcabado: false) == "en curso")
        let raro = WireStep(step: 1, name: "rm -rf\u{202E}", state: .done, ms: nil, detail: nil, at: 0, io: false)
        #expect(Pasos.nombre(raro) == "Herramienta")
        #expect(Pasos.duracion(120) == "120 ms")
        #expect(Pasos.duracion(1400) == "1,4 s")
        #expect(Pasos.duracion(125_000) == "2 min 5 s")
    }
}
