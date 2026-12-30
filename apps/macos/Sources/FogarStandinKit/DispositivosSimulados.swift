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
    private var apagadas: Set<String> = []
    private var tele: String? = "d-2"
    /// It was the first to offer it, until someone chooses.
    private var elegida = false
    /// The person of each profile of the screen; the second one is no longer on it.
    private var perfiles: [(id: String, nombre: String, presente: Bool, de: String?)] = [
        ("tv:leo", "Leo", true, "u-3"), ("tv:invitados", "Invitados", false, nil),
    ]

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
         "scopes": permisos, "capabilities": tipo == "screen" ? ["tv", "audio"] : NSNull(),
         "last_seen_at": fecha(hace: desde == nil ? 260_000 : 5), "connected": desde != nil,
         "connected_since": desde.map(fecha) ?? NSNull(), "stt_language": "es", "stt_vad_thold": 0.5, "tts_voice": "voz-clara",
         "tts_speed": 1.0, "output_mode": tipo == "web" ? ["text"] : ["audio", "text"], "silence_timeout_s": 30.0,
         "push_enabled": avisos, "tool_calls_enabled": false]
    }

    private static func llamada(_ n: Int) -> [String: Any] {
        let donde: Any = n % 11 == 0 ? NSNull() : ["id": "d-2", "name": "Pantalla del salón"]
        let quien: Any = n % 4 == 0 ? NSNull() : ["id": "u-2", "name": "Marta"]
        return ["id": n, "at": fecha(hace: Double(71 - n) * 4000), "conversation_id": NSNull(), "masked": false, "tool": n % 3 == 0 ? "tv.pause" : "tv.play",
                "outcome": n % 9 == 0 ? "device_offline" : "ok", "ms": 90 + n * 7, "device": donde, "user": quien]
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
        case .toolFamilies: return RespuestaSimulada(200, [familia])
        case .toolCalls:
            return RespuestaSimulada(200, (1..<(id.flatMap(Int.init) ?? 71)).reversed().prefix(30).map(Self.llamada))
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
        case .deviceSay: return decir(id, cuerpo["text"] as? String ?? "")
        default: return nil
        }
    }

    func decir(_ id: String?, _ texto: String) -> RespuestaSimulada {
        func no(_ n: UInt16, _ codigo: String) -> RespuestaSimulada { RespuestaSimulada(n, ["detail": ["code": codigo]]) }
        guard let a = aparatos.first(where: { $0["id"] as? String == id }), a["user_id"] is NSNull, a["is_active"] as? Bool == true else { return no(404, "device_not_found") }
        if texto.isEmpty || texto.unicodeScalars.count > 1000 { return no(422, "invalid_params") }
        if a["push_enabled"] as? Bool != true { return no(409, "push_disabled") }
        return a["connected"] as? Bool == true ? RespuestaSimulada(202, ["ok": true]) : no(409, "device_offline")
    }

    mutating func responder(_ op: WireGatewayOp, id: String?, sub: String?, cuerpo c: [String: Any]) -> RespuestaSimulada? {
        switch op {
        case .toolFamilySet:
            guard id == "tv" else { return RespuestaSimulada(404, ["detail": ["code": "family_not_found"]]) }
            if let d = c["device_id"] as? String {
                guard let a = aparatos.first(where: { $0["id"] as? String == d }) else { return .error(404, "Client not found") }
                if a["user_id"] is String { return RespuestaSimulada(422, ["detail": ["code": "family_not_allowed"]]) }
                guard a["is_active"] as? Bool == true, (a["scopes"] as? [String])?.contains("tools:provide") == true else {
                    return RespuestaSimulada(422, ["detail": ["code": "device_cannot_provide"]])
                }
            }
            tele = c["device_id"] as? String
            elegida = tele != nil
            return RespuestaSimulada(200, familia)
        case .deviceToolSet, .deviceProfileSet, .deviceProfileDelete:
            guard let id, let sub, aparatos.contains(where: { $0["id"] as? String == id }) else { return .error(404, "Client not found") }
            if op == .deviceToolSet {
                if c["enabled"] as? Bool == false { apagadas.insert("\(id) \(sub)") } else { apagadas.remove("\(id) \(sub)") }
                return RespuestaSimulada(204)
            }
            guard let i = perfiles.firstIndex(where: { $0.id == sub }) else { return RespuestaSimulada(404, ["detail": ["code": "profile_not_found"]]) }
            if op == .deviceProfileDelete { perfiles.remove(at: i); return RespuestaSimulada(204) }
            let quien = c["user_id"] as? String
            if let quien, perfiles.contains(where: { $0.id != sub && $0.de == quien }) { return RespuestaSimulada(409, ["detail": ["code": "profile_conflict"]]) }
            perfiles[i].de = quien
            return RespuestaSimulada(204)
        default: return responder(op, id: id, cuerpo: c)
        }
    }

    private var familia: [String: Any] { ["family": "tv", "device_id": tele ?? NSNull(), "assigned": elegida] }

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
                ["name": "tv.play", "confirm": false], ["name": "tv.pause", "confirm": false], ["name": "tv.power_off", "confirm": true],
            ].map { t in t.merging(["enabled": !apagadas.contains("\(aparatos[i]["id"] as? String ?? "") \(t["name"] as? String ?? "")")]) { $1 } }]
            return RespuestaSimulada(200, aparatos[i].merging(["tools": tools]) { $1 })
        case .deviceProfiles:
            return RespuestaSimulada(200, aparatos[i]["client_type"] as? String == "screen"
                ? perfiles.map { p -> [String: Any] in
                    ["id": p.id, "label": p.nombre, "present": p.presente, "user": p.de.map { ["id": $0, "name": $0 == "u-3" ? "Leo" : "Otra persona"] } ?? NSNull() as Any]
                } : [])
        case .deviceUpdate:
            aparatos[i].merge(c) { $1 }
        case .deviceRotateKey:
            if let de = aparatos[i]["user_id"] as? String, de != PersonasSimuladas.yo { return .error(403, "others_credential") }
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
