import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

private nonisolated func corriendo(_ c: String, desde: Int? = nil, pasos: [WireStep] = []) -> WireRunningTurn {
    WireRunningTurn(conversation: c, turn_id: "t-\(c)", since_ms: desde, progress: .thinking, tool: nil, steps: pasos, steps_left_out: 0)
}

@Suite struct TrabajosTests {
    private func pide(_ c: String, _ id: String = "p", alto: Bool = false) -> WireApproval {
        WireApproval(id: id, conversation: c, kind: .exec, title: "x", summary: "ls", risk: alto ? .high : .normal,
                     expires_at: nil, resolved: nil, cut: false)
    }
    private func chat(_ id: String, corre: Bool = false) -> WireSummary {
        WireSummary(id: id, title: id, private: true, last_turn_at: nil, running: corre, group: nil, agent: nil, device: nil, deleting: false)
    }

    @Test func unTrabajoPorConversacionYSoloLoQueSeSabe() {
        let t = Trabajo.lista([chat("quieta"), chat("corre", corre: true), chat("mia", corre: true), chat("ajena"), chat("mixta")], corren: nil,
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

    @Test func loQueCorreLoDiceUnaSolaFuente() {
        let permite: (WireApproval) -> Permite = { Bandeja.permite($0, puedeAlto: true) }
        let corren = [corriendo("fuera"), corriendo("abierta"), corriendo("pide")]
        let t = Trabajo.lista([chat("abierta"), chat("acabada", corre: true), chat("pide", corre: true)], corren: corren,
                              piden: [pide("pide")], permite: permite)
        // Not the list's mark, and one the list does not bring is there too, once.
        #expect(t.map(\.id) == ["abierta", "pide", "fuera"])
        #expect(t.map(\.estado) == [.marcha, .espera, .marcha])
        #expect(t[2].chat == nil && t.allSatisfy { $0.turno != nil })
        #expect(Trabajo.lista([chat("a", corre: true)], corren: [], piden: [], permite: permite).isEmpty)
    }

    @Test func loQueHaceAhoraYLosPasosDeAntes() {
        func paso(_ n: UInt32, _ e: WireStepState) -> WireStep {
            WireStep(step: n, name: "p\(n)", state: e, ms: nil, detail: nil, at: 0, io: false)
        }
        func t(_ c: WireRunningTurn?) -> Trabajo { Trabajo(id: "c", chat: nil, estado: .marcha, permisos: [], turno: c) }
        let dos = t(corriendo("c", desde: 60_000, pasos: [paso(1, .done), paso(2, .running), paso(3, .running), paso(4, .failed)]))
        #expect(dos.ahora == "Usando p3…" && dos.pasos.map(\.step) == [1, 2, 4])
        #expect(dos.desde == Date(timeIntervalSince1970: 60))
        #expect(t(corriendo("c")).ahora == "Pensando…" && t(corriendo("c")).desde == nil)
        #expect(t(nil).ahora == "Fogar está en ello" && t(nil).pasos.isEmpty)
        let a = Date(timeIntervalSince1970: 0)
        #expect(Textos.hace(a, ahora: a + 59) == "hace unos segundos")
        #expect(Textos.hace(a, ahora: a + 120) == "hace 2 min")
        #expect(Textos.hace(a + 5, ahora: a) == "hace unos segundos") // the clock was moved
    }

    @Test func minutosQueQuedan() {
        let a = Date(timeIntervalSince1970: 0)
        #expect(Textos.minutosPara(a + 1, ahora: a) == "1 min")
        #expect(Textos.minutosPara(a + 1740, ahora: a) == "29 min")
        #expect(Textos.minutosPara(a + 5400, ahora: a) == "1 h 30 min")
        #expect(Textos.minutosPara(a, ahora: a) == nil)
    }
}

@Suite(.serialized) struct ActividadPorElSocket {
    private let on = WireRequest.watchActivity(WireWatchActivity(on: true))
    private let off = WireRequest.watchActivity(WireWatchActivity(on: false))

    /// Answers the watch and pushes `turnos` one after another.
    private func agente(_ r: Registro, _ turnos: [[WireRunningTurn]]) -> @Sendable (WireRequest) -> [WireResponse] {
        let base = agenteConversacion(r)
        return { req in
            guard case .watchActivity(let w) = req else { return base(req) }
            r.anotar(req)
            return [.activityWatch(w)] + (w.on ? turnos.map { .activity(WireRunningTurns(turns: $0)) } : [])
        }
    }

    /// Asked only while it is looked at; each set replaces the one before and is never taken for
    /// the answer to another request.
    @Test func cadaConjuntoSustituyeAlAnterior() async throws {
        let r = Registro()
        let agent = try FakeAgent(agente(r, [[corriendo("a"), corriendo("b")], [corriendo("b")]]))
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(link.enMarcha == nil && r.cuantos(on) == 0)
        link.mirarActividad(true)
        link.mirarActividad(true)
        async let otra = link.pedir(.cancelTurn)
        #expect(try await otra == .turnCancelSent)
        #expect(await esperar { link.enMarcha == [corriendo("b")] })
        link.recibir(.activity(WireRunningTurns(turns: [])))
        #expect(link.enMarcha == [])
        link.mirarActividad(false)
        #expect(await esperar { r.cuantos(off) == 1 } && r.cuantos(on) == 1)
        link.recibir(.activity(WireRunningTurns(turns: [corriendo("tarde")])))
        #expect(link.enMarcha == [], "one on its way when it stopped")
    }

    /// Coming in sight while the connection still asks for its approvals and alerts: asked once,
    /// after them (the agent closes on a request with another one behind it).
    @Test func alMirarNadaMasConectarSePideUnaVez() async throws {
        let r = Registro()
        let agent = try FakeAgent(pausa: { if case .watchAlerts = $0 { .milliseconds(500) } else { nil } }, agente(r, [[corriendo("a")]]))
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { r.pedidos.contains(.watchApprovals) })
        link.mirarActividad(true)
        #expect(await esperar { link.enMarcha == [corriendo("a")] })
        // Answered in order: whatever else was asked before this one has reached the agent.
        #expect(try await link.pedir(.cancelTurn) == .turnCancelSent)
        #expect(r.cuantos(on) == 1)
    }

    @Test func otraConexionVuelveAPedirlo() async throws {
        let r = Registro()
        let agent = try FakeAgent(cerrarTras: { if case .watchActivity = $0 { r.cuantos($0) == 1 } else { false } },
                                  agente(r, [[corriendo("a")]]))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        link.mirarActividad(true)
        #expect(await esperar { !conv.vivo && r.cuantos(on) == 1 })
        #expect(link.enMarcha == [corriendo("a")], "the last known, as the list")
        #expect(await esperar { conv.vivo && r.cuantos(on) == 2 })
    }

    @Test func otraCuentaLoVacia() async throws {
        let r = Registro()
        let agent = try FakeAgent(agente(r, [[corriendo("a")]]))
        let (link, conv) = try await conectar(agent)
        defer { link.stop() }
        link.mirarActividad(true)
        #expect(await esperar { link.enMarcha != nil })
        conv.olvidarCuenta()
        #expect(link.enMarcha == nil)
        // In sight: asked again, so what is already the next person's is not lost.
        #expect(await esperar { r.cuantos(on) == 2 && link.enMarcha != nil })
        link.mirarActividad(false)
        conv.olvidarCuenta()
        try await Task.sleep(for: .milliseconds(200))
        #expect(link.enMarcha == nil && r.cuantos(on) == 2)
    }
}
