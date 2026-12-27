import FogarWire
import Foundation

struct CasaSimulada: AreaSimulada {
    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? { nil }

    func apertura() -> String { "" }
    mutating func latido() -> String? { nil }
}
