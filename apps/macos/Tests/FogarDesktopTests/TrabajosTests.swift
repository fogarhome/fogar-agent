import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

@Suite struct TrabajosTests {
    private func pide(_ c: String, _ id: String = "p", alto: Bool = false) -> WireApproval {
        WireApproval(id: id, conversation: c, kind: .exec, title: "x", summary: "ls", risk: alto ? .high : .normal,
                     expires_at: nil, resolved: nil, cut: false)
    }
    private func chat(_ id: String, corre: Bool = false) -> WireSummary {
        WireSummary(id: id, title: id, private: true, last_turn_at: nil, running: corre, group: nil)
    }

    @Test func unTrabajoPorConversacionYSoloLoQueSeSabe() {
        let t = Trabajo.lista([chat("quieta"), chat("corre", corre: true), chat("mia", corre: true), chat("ajena"), chat("mixta")],
                              piden: [pide("mia", "1"), pide("mia", "2"), pide("ajena", alto: true),
                                      pide("mixta", "a", alto: true), pide("mixta", "b"), pide("vieja")],
                              permite: { Bandeja.permite($0, puedeAlto: false) })
        #expect(t.map(\.id) == ["corre", "mia", "ajena", "mixta", "vieja"])
        #expect(t.map(\.estado) == [.marcha, .espera, .otro, .espera, .espera])
        #expect(t[3].permisos.map(\.id) == ["b"]) // the one this account can answer
        #expect(Textos.resumenTrabajos(t) == "3 trabajos te esperan, 1 en marcha y 1 espera a otra persona.")
        #expect(Textos.resumenTrabajos([t[0]]) == "Nada te espera. Hay 1 en marcha.")
        #expect(Textos.resumenTrabajos([t[1]]) == "1 trabajo te espera.")
        #expect(Textos.resumenTrabajos([]) == "Nada en marcha.")
    }

    @Test func losPasosSonDelTurnoVivoEntero() {
        func t(_ id: String, _ o: WireOutcome?, _ n: UInt32) -> WireEntry {
            .turn(WireTurn(turn_id: id, source: .mine, by_name: nil, by_self: true, reply: "", progress: nil, tool: nil, outcome: o,
                           error_code: nil, history_id: nil,
                           steps: [WireStep(step: n, name: "x", state: .done, ms: 1, detail: nil, at: 0, io: false)]))
        }
        // A message folded into the running turn splits it in two.
        let v = Trabajo.turnoVivo([t("viejo", .done, 9), t("t", .done, 1), .message(mensaje("y esto")), t("t", nil, 2)])
        #expect(v?.pasos.map(\.step) == [1, 2])
        #expect(Trabajo.turnoVivo([t("viejo", .done, 9)]) == nil)
    }

    @Test func minutosQueQuedan() {
        let a = Date(timeIntervalSince1970: 0)
        #expect(Textos.minutosPara(a + 1, ahora: a) == "1 min")
        #expect(Textos.minutosPara(a + 1740, ahora: a) == "29 min")
        #expect(Textos.minutosPara(a + 5400, ahora: a) == "1 h 30 min")
        #expect(Textos.minutosPara(a, ahora: a) == nil)
    }
}
