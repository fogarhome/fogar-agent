import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A patch that keeps the one entry there is, adds `append` to its reply and then `cola`.
nonisolated func parcheAlFinal(_ seq: UInt32, _ append: String, cola: [WireEntry] = []) -> WireResponse {
    .conversationPatch(WireConversationPatch(seq: seq, head: nil, drop: 0, keep: 1, append: append,
                                             tail: cola, count: UInt32(1 + cola.count)))
}

/// IPC v23: between whole views the agent sends `conversation_patch`. One that applies moves the
/// view on; one that does not (here a gap in the numbering) never shows a wrongly joined text: the
/// view stays and the app asks for the whole view again, once.
@Suite(.serialized) struct ParchesPorElSocket {
    @Test func unParcheQueNoEncajaPideLaVistaEntera() async throws {
        let registro = Registro()
        let inicial = vista([turno("t1", reply: "hola")])
        let despues = vista([turno("t1", reply: "hola mundo!")])
        let base = agenteConversacion(registro, inicial: inicial)
        let agent = try FakeAgent(pausa: { req in
            // The re-subscription's answer comes late: meanwhile the view must stay as it was.
            if case .subscribeConversation = req, registro.cuantos(.subscribeConversation) > 0 { .milliseconds(300) } else { nil }
        }) { req in
            let respuestas = base(req) // notes the request
            switch req {
            case .subscribeConversation where registro.cuantos(.subscribeConversation) > 1:
                return [.conversationSubscribed, .conversation(despues)]
            case .sendText:
                return [.textAccepted, parcheAlFinal(1, " mundo")]
            case .cancelTurn:
                // No frame 2: neither of these may be joined to what is shown.
                return [parcheAlFinal(3, "XX"), parcheAlFinal(4, "YY"), .turnCancelSent]
            case .stopListening:
                // Numbered again from the whole view.
                return [.listenStopped, parcheAlFinal(1, "?", cola: [.message(mensaje("y"))])]
            default:
                return respuestas
            }
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == inicial })

        #expect(try await link.pedir(.sendText(WireSendText(text: "hola", interrupt: false))) == .textAccepted)
        let unida = vista([turno("t1", reply: "hola mundo")])
        #expect(await esperar { link.vista == unida })

        #expect(try await link.pedir(.cancelTurn) == .turnCancelSent)
        #expect(link.vista == unida, "a gap is never joined")
        #expect(await esperar { link.vista == despues })
        #expect(registro.cuantos(.subscribeConversation) == 2, "asked again once, not once per bad patch")

        #expect(try await link.pedir(.stopListening) == .listenStopped)
        #expect(await esperar { link.vista == vista(entradas: [.turn(turno("t1", reply: "hola mundo!?")), .message(mensaje("y"))]) })
        #expect(registro.cuantos(.subscribeConversation) == 2)
    }

    /// A request still waiting when the re-subscription's `conversation_subscribed` arrives: that
    /// frame is not its answer, and its own answer still reaches it.
    @Test func laSuscripcionNoRespondeAUnaPeticionPendiente() async throws {
        let registro = Registro()
        let inicial = vista([turno("t1", reply: "hola")])
        let despues = vista([turno("t1", reply: "hola mundo")])
        let base = agenteConversacion(registro, inicial: inicial)
        let agent = try FakeAgent { req in
            let respuestas = base(req) // notes the request
            switch req {
            case .subscribeConversation where registro.cuantos(.subscribeConversation) > 1:
                // The pending Cancel's answer only after the re-subscription's (a fake's order).
                return [.conversationSubscribed, .conversation(despues), .turnCancelSent]
            case .cancelTurn:
                return [parcheAlFinal(2, "XX")] // a gap, and no answer yet
            default:
                return respuestas
            }
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(await esperar { link.vista == inicial })
        // The watches asked on connecting are answered first: this fake answers the Cancel out of
        // order, and one of them in between would take its place.
        #expect(await esperar { registro.pedidos.contains(.watchAlerts) })
        _ = try await link.pedir(.stopListening)
        #expect(try await link.pedir(.cancelTurn) == .turnCancelSent)
        #expect(await esperar { link.vista == despues })
        #expect(registro.cuantos(.subscribeConversation) == 2)
    }

    /// A patch that does not apply during the handshake: the view stays, the whole view is asked
    /// for, and the approvals (the next send) wait for `conversation_subscribed`, so the agent never
    /// finds a request queued behind the re-subscription (`MacIpcConn::attributable`).
    @Test(arguments: [true, false])
    func unParcheRotoAlConectar(contesta: Bool) async throws {
        let registro = Registro()
        let inicial = vista([turno("t1", reply: "hola")])
        let despues = vista([turno("t1", reply: "hola mundo")])
        let base = agenteConversacion(registro, inicial: inicial)
        let agent = try FakeAgent { req in
            let respuestas = base(req) // notes the request
            guard case .subscribeConversation = req else { return respuestas }
            if registro.cuantos(.subscribeConversation) == 1 {
                return [.conversationSubscribed, .conversation(inicial), parcheAlFinal(5, "XX")]
            }
            // `contesta == false`: an agent that never answers the re-subscription (only to see
            // that nothing is sent behind it meanwhile).
            return contesta ? [.conversationSubscribed, .conversation(despues)] : [.conversation(despues)]
        }
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        #expect(link.vista == inicial || link.vista == despues, "never the patch joined")
        #expect(await esperar { link.vista == despues })
        if contesta {
            #expect(await esperar { registro.pedidos.contains(.watchApprovals) })
            let pedidos = registro.pedidos
            let suscripciones = pedidos.indices.filter { pedidos[$0] == .subscribeConversation }
            let aprobaciones = try #require(pedidos.firstIndex(of: .watchApprovals))
            #expect(suscripciones.count == 2 && suscripciones[1] < aprobaciones)
        } else {
            try await Task.sleep(for: .milliseconds(500))
            #expect(!registro.pedidos.contains(.watchApprovals), "held behind the re-subscription")
            #expect(registro.cuantos(.subscribeConversation) == 2)
        }
    }
}
