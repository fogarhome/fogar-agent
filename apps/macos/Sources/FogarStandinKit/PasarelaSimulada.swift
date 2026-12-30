import FogarWire
import Foundation

/// One part of the stand-in's gateway (`gateway_call`), with synthetic data that changes in memory.
/// `nil`: the operation is another part's. `cuerpo` is what the app sent, already parsed.
public protocol AreaSimulada: Sendable {
    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada?
    /// For the operations with a second id (`sub`).
    mutating func responder(_ op: WireGatewayOp, id: String?, sub: String?, cuerpo: [String: Any]) -> RespuestaSimulada?
}

extension AreaSimulada {
    public mutating func responder(_ op: WireGatewayOp, id: String?, sub: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        responder(op, id: id, cuerpo: cuerpo)
    }
}

public struct RespuestaSimulada: Sendable {
    public let estado: UInt16
    public let json: String

    /// `valor`: anything `JSONSerialization` writes; `nil`, an empty body.
    public init(_ estado: UInt16 = 200, _ valor: Any? = nil) {
        self.estado = estado
        json = valor.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// `texto` as it is, not JSON.
    public init(crudo texto: String) { (estado, json) = (200, texto) }

    public static func error(_ estado: UInt16, _ codigo: String) -> Self { Self(estado, ["detail": codigo]) }
}

public struct PasarelaSimulada: Sendable {
    /// Each part, in a file of its own.
    var areas: [any AreaSimulada] = [PersonasSimuladas(), DispositivosSimulados(), SistemaSimulado(), CasaSimulada()]

    /// OpenClaw's own page answers what the home's state says.
    public mutating func poner(openclaw e: WireService) {
        for i in areas.indices {
            if var s = areas[i] as? SistemaSimulado { s.openclaw = e; areas[i] = s }
        }
    }
    /// `gateway 403|offline|timeout|busy|lento|ok`: every call fails that way (or takes 3 s).
    public var fallo: String?

    public init() {}

    /// The answer in parts, as the agent sends them.
    public mutating func contestar(_ c: WireGatewayCall) -> [WireResponse] {
        switch fallo {
        case "offline": return [.gatewayFailed(WireGatewayFailed(reason: .offline))]
        case "timeout": return [.gatewayFailed(WireGatewayFailed(reason: .timeout))]
        case "busy": return [.gatewayFailed(WireGatewayFailed(reason: .busy))]
        case let f?:
            if let n = UInt16(f) { return Self.partes(.error(n, n == 403 ? "missing_scope" : "simulated")) }
        case nil: break
        }
        let cuerpo = c.body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        for i in areas.indices {
            if let r = areas[i].responder(c.op, id: c.id, sub: c.sub, cuerpo: cuerpo) { return Self.partes(r) }
        }
        return Self.partes(.error(404, "not_simulated"))
    }

    /// What the house stream sends next: called every second while someone reads it.
    public mutating func latido() -> String? {
        for i in areas.indices {
            if var casa = areas[i] as? CasaSimulada {
                defer { areas[i] = casa }
                return casa.latido()
            }
        }
        return nil
    }

    /// The first bytes of a house stream (`status`, `snapshot`).
    public func apertura() -> String { areas.lazy.compactMap { $0 as? CasaSimulada }.first?.apertura() ?? "" }

    public static func partes(_ r: RespuestaSimulada) -> [WireResponse] {
        let todo = Array(r.json)
        let trozos = stride(from: 0, to: max(todo.count, 1), by: 6000).map { String(todo[$0..<min($0 + 6000, todo.count)]) }
        return trozos.enumerated().map { i, t in
            .gatewayPart(WireGatewayPart(status: r.estado, text: t, last: i == trozos.count - 1))
        }
    }
}
