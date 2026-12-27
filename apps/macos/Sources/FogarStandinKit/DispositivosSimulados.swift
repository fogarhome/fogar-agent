import FogarWire
import Foundation

/// The home's devices and pairing codes, all invented. A code is used by «a speaker» on its fourth
/// look. `FOGAR_STANDIN_MUCHOS=1`: 60 devices, with very long names.
struct DispositivosSimulados: AreaSimulada {
    static let este = "d-4"
    private struct Codigo: Sendable {
        let id: String
        var estado = "open"
        var vistas = 0
        let permisos: [String]
        var aparato: String?
    }

    /// JSON objects: only values `JSONSerialization` writes.
    private nonisolated(unsafe) var aparatos: [[String: Any]]
    private var codigos: [Codigo] = []
    private var siguiente = 100

    init(muchos: Bool = ProcessInfo.processInfo.environment["FOGAR_STANDIN_MUCHOS"] == "1") {
        let yo = PersonasSimuladas.yo
        aparatos = [
            Self.aparato("d-1", "Altavoz de la cocina", "esp32", desde: 3 * 3600, avisos: true),
            Self.aparato("d-2", "Pantalla del salón", "screen", desde: 30 * 3600, avisos: true,
                         permisos: ["conversations:write", "tools:provide"]),
            Self.aparato("d-3", "Home Assistant", "ha", desde: 50 * 3600,
                         permisos: ["conversations:write", "home:read", "homeassistant:bridge", "home:announce"]),
            Self.aparato(Self.este, "MacBook Air de Sito", "app", de: yo, desde: 600, avisos: true),
            Self.aparato("d-5", "Navegador del trabajo", "web", de: yo),
            Self.aparato("d-6", "Teléfono de Marta", "app", de: "u-2", desde: 60, avisos: true),
            Self.aparato("d-7", "Altavoz viejo", "esp32", activo: false),
        ]
        if muchos {
            aparatos += (8...60).map {
                Self.aparato("d-\($0)", "Altavoz de la habitación del fondo a la derecha con un nombre larguísimo \($0)",
                             ["esp32", "app", "web", "screen"][$0 % 4], de: $0 % 3 == 0 ? "u-6" : nil, desde: $0 % 2 == 0 ? 900 : nil)
            }
        }
    }

    private static func fecha(hace s: Double) -> String { Date(timeIntervalSinceNow: -s).ISO8601Format() }

    private static func aparato(_ id: String, _ nombre: String, _ tipo: String?, de persona: String? = nil, desde: Double? = nil,
                                activo: Bool = true, avisos: Bool = false, permisos: [String] = ["conversations:write"]) -> [String: Any] {
        ["id": id, "name": nombre, "key_fp": huella(), "is_active": activo, "client_type": tipo ?? NSNull(),
         "default_agent": NSNull(), "allowed_agents": NSNull(), "created_at": fecha(hace: 9e6), "user_id": persona ?? NSNull(),
         "scopes": permisos, "last_seen_at": fecha(hace: desde == nil ? 260_000 : 5), "connected": desde != nil,
         "connected_since": desde.map(fecha) ?? NSNull(), "stt_language": "es", "stt_vad_thold": 0.5, "tts_voice": "voz-clara",
         "tts_speed": 1.0, "output_mode": tipo == "web" ? ["text"] : ["audio", "text"], "silence_timeout_s": 30.0,
         "push_enabled": avisos, "tool_calls_enabled": false]
    }

    private static func huella() -> String { String(format: "%08x", UInt32.random(in: .min ... .max)) }
    /// Obviously not a real key.
    private static func clave() -> String { "clave-de-mentira-" + huella() + huella() }

    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        switch op {
        case .devices: return RespuestaSimulada(200, aparatos)
        case .myDevices:
            return RespuestaSimulada(200, aparatos.filter { $0["user_id"] as? String == PersonasSimuladas.yo }
                .map { $0.merging(["current": $0["id"] as? String == Self.este]) { $1 } })
        case .deviceCreate:
            siguiente += 1
            let a = Self.aparato("d-\(siguiente)", cuerpo["name"] as? String ?? "", cuerpo["client_type"] as? String)
            aparatos.append(a)
            return RespuestaSimulada(201, a.merging(["client_key": Self.clave()]) { $1 })
        case .device, .deviceUpdate, .deviceDelete, .deviceRotateKey, .deviceProfiles, .myDeviceDelete:
            guard let i = aparatos.firstIndex(where: { $0["id"] as? String == id }) else { return .error(404, "not_found") }
            return uno(i, op, cuerpo)
        case .toolFamilies: return RespuestaSimulada(200, [["family": "tv", "device_id": "d-2", "assigned": true]])
        case .pairings: return RespuestaSimulada(200, codigos.map { objeto($0) })
        case .pairingOpen:
            if codigos.count(where: { $0.estado == "open" }) >= 5 { return .error(409, "too_many_pairings") }
            siguiente += 1
            let c = Codigo(id: "p-\(siguiente)", permisos: cuerpo["scopes"] as? [String] ?? [])
            codigos.append(c)
            return RespuestaSimulada(201, objeto(c).merging(["code": String(format: "%06d", Int.random(in: 0..<1_000_000))]) { $1 })
        case .pairing:
            guard let i = codigos.firstIndex(where: { $0.id == id }) else { return .error(404, "not_found") }
            codigos[i].vistas += 1
            if codigos[i].estado == "open", codigos[i].vistas >= 4 {
                siguiente += 1
                codigos[i].estado = "used"
                codigos[i].aparato = "d-\(siguiente)"
                aparatos.append(Self.aparato("d-\(siguiente)", "Altavoz del pasillo", "esp32", desde: 1, permisos: codigos[i].permisos))
            }
            return RespuestaSimulada(200, objeto(codigos[i]))
        case .pairingCancel:
            guard let i = codigos.firstIndex(where: { $0.id == id && $0.estado == "open" }) else { return .error(404, "not_found") }
            codigos[i].estado = "cancelled"
            return RespuestaSimulada(204)
        default: return nil
        }
    }

    private func objeto(_ c: Codigo) -> [String: Any] {
        ["id": c.id, "state": c.estado, "burned": false, "expires_at": Date(timeIntervalSinceNow: 600).ISO8601Format(),
         "client_id": c.aparato ?? NSNull(), "client_name": c.aparato == nil ? NSNull() : "Altavoz del pasillo" as Any,
         "template": ["scopes": c.permisos]]
    }

    private mutating func uno(_ i: Int, _ op: WireGatewayOp, _ c: [String: Any]) -> RespuestaSimulada {
        switch op {
        case .device:
            guard (aparatos[i]["scopes"] as? [String])?.contains("tools:provide") == true else { return RespuestaSimulada(200, aparatos[i]) }
            let tools: [String: Any] = ["family": "tv", "online": true, "tools": [
                ["name": "tv.play", "confirm": false, "enabled": true], ["name": "tv.pause", "confirm": false, "enabled": true],
            ]]
            return RespuestaSimulada(200, aparatos[i].merging(["tools": tools]) { $1 })
        case .deviceProfiles:
            return RespuestaSimulada(200, aparatos[i]["client_type"] as? String == "screen"
                ? [["id": "perfil-1", "label": "Leo", "present": true, "user": ["id": "u-3", "name": "Leo"]] as [String: Any]] : [])
        case .deviceUpdate:
            aparatos[i].merge(c) { $1 }
        case .deviceRotateKey:
            aparatos[i]["key_fp"] = Self.huella()
            return RespuestaSimulada(200, aparatos[i].merging(["client_key": Self.clave()]) { $1 })
        case .myDeviceDelete:
            // The stand-in's only wrong password.
            if (c["current_password"] as? String ?? "").count < 8 { return .error(403, "invalid_current_password") }
            aparatos.remove(at: i)
            return RespuestaSimulada(204)
        default:
            aparatos.remove(at: i)
            return RespuestaSimulada(204)
        }
        return RespuestaSimulada(200, aparatos[i])
    }
}
