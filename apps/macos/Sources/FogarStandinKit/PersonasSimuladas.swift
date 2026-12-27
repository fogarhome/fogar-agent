import FogarWire
import Foundation

struct PersonasSimuladas: AreaSimulada {
    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? { nil }
}
