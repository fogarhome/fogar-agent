import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A patch that keeps the one entry there is, adds `append` to its reply and then `cola`.
nonisolated func parcheAlFinal(_ seq: UInt32, _ append: String, cola: [WireEntry] = []) -> WireResponse {
    .conversationPatch(WireConversationPatch(seq: seq, head: nil, drop: 0, keep: 1, append: append,
                                             tail: cola, count: UInt32(1 + cola.count)))
}

/// IPC v21: between whole views the agent sends `conversation_patch`. One that applies moves the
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
}
