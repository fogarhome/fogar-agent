import FogarWire
import Foundation
import Observation
import Testing
@testable import FogarDesktop

// The floating alert's panel (AvisosView.swift) while a reply streams, with an order's alert on
// it and another waiting (IPC v22, #147). Which orders come forward depends on «Recibir avisos en
// este Mac» (`notify_device`), which `Avisos.llama` read from `link.vista`, replaced on every token:
// the panel ran again on every token while it was open. It reads `link.cabecera` now (H5 batch C's
// snapshot, written only when it changes). On a LIVE link, over the 400 tokens of
// `RepintadoPorToken`: a budget for the panel's reads, a mirror of the old reads as the baseline,
// and the panel still follows the switch both ways.
// Counts are printed as `REPINTADO work=alert-panel-invalidations ...` so the CI log can be grepped.

@Suite(.serialized, .sinCompetir) struct RepintadoAvisos {
    typealias Escena = RepintadoPorToken

    /// An order's alert that does not ring (as they come unless the person chose a voice).
    static func encargo(_ id: String, hace: Int) -> WireAlert {
        WireAlert(id: id, kind: .order, text: "Correo", due_ms: 1_800_000_000_000 - hace * 1000, late: false, ring: false,
                  ring_until_ms: nil, home: false, conversation: "c1", voice: nil, outcome: .done, sticky: false)
    }

    /// The open conversation with `reply` so far, the switch as `avisos` says.
    static func conversacion(reply: String, acabado: Bool, avisos: Bool) -> WireConversation {
        vista(entradas: Escena.historia() + [.turn(Escena.turnoDe("t19", reply: reply, acabado: acabado, pasos: [Escena.paso(1, at: 0)]))],
              activity: acabado ? .idle : .awaitingReply, avisos: avisos)
    }

    /// `Avisos.enCola` as #147 wrote it (Avisos.swift:91 and :100-113 at 6e82c09): `llama` read
    /// `link.vista?.notify_device`. `suena` and `mostrados` are left out: neither is observed, and
    /// with alerts that do not ring and were never on screen the count is the same.
    static func enColaAntes(_ m: Avisos) -> Int {
        m.alertas.count { $0.id != m.dibujado?.id && $0.kind == .order && m.link.vista?.notify_device == true }
    }

    /// `ContenidoAviso.body` (AvisosView.swift:16, :33, :72, :78, :97 and :105) and `BotonVozAviso`
    /// (:129): what the open panel reads. `antes`: its queue read the old way.
    static func panel(_ m: Avisos, antes: Bool) {
        guard let a = m.dibujado else { return }
        _ = m.hablando(a)
        _ = antes ? enColaAntes(m) : m.enCola
        _ = m.fallos[a.id]
        _ = m.ocupados.contains(a.id)
        _ = m.conTeclado
    }

    @Test func elPanelDeUnEncargoNoSigueLosTokens() async throws {
        let respuesta = Escena.respuesta()
        let tokens = Escena.trocear(respuesta, en: Escena.tokens)
        let antesDelTurno = vista(entradas: Escena.historia(), activity: .idle, avisos: true)
        let base = Self.conversacion(reply: "", acabado: false, avisos: true)
        let fin = Self.conversacion(reply: respuesta, acabado: true, avisos: true)
        let apagado = Self.conversacion(reply: respuesta, acabado: true, avisos: false)
        #expect(base.entries.count == Escena.entradas)
        // The one due first comes forward; the other waits («1 más»).
        let encargos = [Self.encargo("e1", hace: 120), Self.encargo("e2", hace: 60)]

        let responder = agenteConversacion(Registro(), inicial: antesDelTurno)
        let agent = try FakeAgent { req in
            if case .watchAlerts = req {
                return [.alertsSubscribed, .alerts(WireAlerts(alerts: encargos)), .automations(WireAutomations(automations: []))]
            }
            return responder(req)
        }
        try await Task.sleep(for: .milliseconds(200))
        let ajustes = UserDefaults(suiteName: "repintado-avisos")!
        ajustes.removePersistentDomain(forName: "repintado-avisos")
        let link = ConversationLink(socketPath: agent.path, verificacion: .rutaYUsuario)
        let conv = Conversacion(link: link)
        // Before `start`: the alerts' push must reach it.
        let avisos = Avisos(link: link, enPantalla: false, defaults: ajustes)
        link.start()
        defer { link.stop() }
        #expect(await esperar { conv.vivo && link.vista == antesDelTurno && avisos.abierto })
        #expect(avisos.flotante?.id == "e1", "an order's, on the Mac that gets the notices")
        #expect(avisos.enCola == 1 && Self.enColaAntes(avisos) == 1)
        // From here to the end nothing awaits: no other frame of the fake agent gets in between.

        var lectores = [
            LectorRepintado("panel-aviso") { Self.panel(avisos, antes: false) },
            LectorRepintado("panel-aviso-antes") { Self.panel(avisos, antes: true) },
        ]
        func paso(_ r: WireResponse) -> [Int] {
            for i in lectores.indices { lectores[i].armar() }
            let antes = lectores.map(\.invalidaciones)
            link.recibir(r)
            for i in lectores.indices { lectores[i].anotar() }
            return zip(lectores, antes).map { $0.invalidaciones - $1 }
        }

        // The turn starts (the patches are numbered from this whole view).
        let inicio = paso(.conversation(base))
        var porToken = [0, 0]
        var aplicados = 0
        for (n, token) in tokens.enumerated() {
            let antes = link.vista?.entries.last
            let d = paso(Escena.parche(n + 1, token))
            porToken[0] += d[0]
            porToken[1] += d[1]
            if case .turn(let a)? = antes, case .turn(let t)? = link.vista?.entries.last, t.reply == a.reply + token {
                aplicados += 1
            }
        }
        let alTerminar = paso(.conversation(fin))
        #expect(avisos.flotante?.id == "e1" && avisos.enCola == 1, "the reply moved nothing on the panel")

        // «Recibir avisos en este Mac» off: the order's alert goes, and the queue with it.
        let alApagar = paso(.conversation(apagado))
        #expect(!avisos.abierto)
        #expect(avisos.enCola == 0 && Self.enColaAntes(avisos) == 0)
        // On again: it comes back, with the other one waiting.
        let alEncender = paso(.conversation(fin))
        #expect(avisos.flotante?.id == "e1")
        #expect(avisos.enCola == 1 && Self.enColaAntes(avisos) == 1)

        print("REPINTADO work=alert-panel-invalidations before=\(porToken[1]) after=\(porToken[0]) tokens=\(tokens.count) "
            + "turn_start=\(inicio[0]) turn_end=\(alTerminar[0]) notify_off=\(alApagar[0]) notify_on=\(alEncender[0])")

        #expect(aplicados == tokens.count, "every patch applied")
        // The baseline: the old reads followed every token.
        #expect(porToken[1] == tokens.count)
        // The budget: the panel no longer does; the turn's start and end may move it once each.
        #expect(porToken[0] == 0, "panel: \(porToken[0]) invalidations over \(tokens.count) tokens")
        #expect(inicio[0] <= 1 && alTerminar[0] <= 1)
        // The switch still reaches it, both ways.
        #expect(alApagar[0] == 1 && alEncender[0] == 1)
        withExtendedLifetime(agent) {}
    }
}
