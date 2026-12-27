import FogarWire
import Foundation

struct SistemaSimulado: AreaSimulada {
    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? { nil }
}
