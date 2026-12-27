import FogarWire
import Foundation

struct DispositivosSimulados: AreaSimulada {
    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? { nil }
}
