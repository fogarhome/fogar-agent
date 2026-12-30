import FogarWire
import Foundation

/// The home's people, roles and agents, all invented, with the gateway's main refusals.
/// `FOGAR_STANDIN_MUCHOS=1`: 40 people, with very long names.
struct PersonasSimuladas: AreaSimulada {
    private struct Persona: Sendable {
        var id, usuario, nombre: String
        var rol = "member"
        var rolPropio: String?
        var agente: String?
        var agentes: [String]?
        var activa = true
        /// Its own agent: id and why it is stopped (nil, ready).
        var propio: (id: String, motivo: String?)?
    }

    private struct Rol: Sendable {
        var id, nombre: String
        var deSerie = false
        var ajustado = false
        var permisos: [String]
    }

    private static let permisos: [(id: String, grupo: String, nombre: String, pista: String, requiere: String?)] = [
        ("house.view", "Casa", "Ver la casa", "Luces, sensores y aparatos", nil),
        ("house.control", "Casa", "Controlar la casa", "Luces, persianas, tele, clima", "house.view"),
        ("house.open", "Casa", "Abrir puertas y desarmar la alarma",
         "También cerraduras y garaje. Ve además lo que no está compartido con los asistentes", "house.control"),
        ("house.announce", "Casa", "Hablar por los altavoces", "Lo que escriba suena en el aparato de la casa que elija", "house.view"),
        ("chat", "Conversaciones", "Hablar con Fogar", "Con los agentes que tenga cada persona", nil),
        ("chat.approve", "Conversaciones", "Aprobar acciones delicadas de un agente", "Las de la casa piden además poder abrir puertas", "chat"),
        ("chat.groups", "Conversaciones", "Renombrar y borrar grupos", "Afecta a las conversaciones de todos", "chat"),
        ("chat.delete", "Conversaciones", "Eliminar conversaciones de la casa", "Del todo y para todos", "chat"),
        ("people", "Personas y aparatos", "Añadir y cambiar personas", "Nunca a quien pueda más que quien lo hace", nil),
        ("roles", "Personas y aparatos", "Crear y asignar roles", "Solo con permisos que ya tenga", "people"),
        ("devices", "Personas y aparatos", "Emparejar y quitar aparatos", "", nil),
        ("status", "Fogar", "Ver el estado y las sesiones", "", nil),
        ("audit", "Fogar", "Ver el registro de cambios", "", nil),
        ("settings", "Fogar", "Cambiar ajustes y reiniciar", "", nil),
    ]
    private static let deMiembro = ["house.view", "house.control", "chat"]

    static let yo = "u-1"
    private var personas: [Persona]
    private var roles = [
        Rol(id: "owner", nombre: "Dueño", deSerie: true, permisos: permisos.map(\.id)),
        Rol(id: "admin", nombre: "Administrador", deSerie: true, permisos: permisos.map(\.id).filter { $0 != "roles" }),
        Rol(id: "member", nombre: "Miembro", deSerie: true, permisos: deMiembro),
        Rol(id: "r-1", nombre: "Peques", permisos: ["house.view", "chat"]),
    ]
    private var avisos: String? = "d-1"
    private var misAvisos: String? = DispositivosSimulados.este
    private var zona = "Europe/Madrid"
    private var siguiente = 100
    private let agentes = ["main", "estudio", "cocina"]

    init(muchos: Bool = ProcessInfo.processInfo.environment["FOGAR_STANDIN_MUCHOS"] == "1") {
        personas = [
            Persona(id: Self.yo, usuario: "sito", nombre: "Sito", rol: "owner"),
            Persona(id: "u-2", usuario: "marta", nombre: "Marta", rol: "admin", agente: "main", agentes: ["main", "estudio"]),
            Persona(id: "u-3", usuario: "leo", nombre: "Leo", rolPropio: "r-1", agente: "estudio", agentes: ["estudio"]),
            Persona(id: "u-4", usuario: "nora", nombre: "Nora", agente: "nora", agentes: ["nora"], propio: ("nora", "agent_changed")),
            Persona(id: "u-5", usuario: "abuela", nombre: "Carmen", agente: "main", agentes: ["main"], activa: false),
        ]
        if muchos {
            personas += (6...40).map {
                Persona(id: "u-\($0)", usuario: "persona\($0).con-un-usuario-larguisimo-que-no-cabe",
                        nombre: "Maximiliana Bartolomea de la Santísima Trinidad y Fernández-Villaverde \($0)",
                        agente: "main", agentes: agentes)
            }
        }
    }

    private func permisos(de p: Persona) -> [String] { roles.first { $0.id == p.rolPropio ?? p.rol }?.permisos ?? [] }

    private func objeto(_ p: Persona) -> [String: Any] {
        ["id": p.id, "username": p.usuario, "display_name": p.nombre, "role": p.rol, "role_id": p.rolPropio ?? NSNull(),
         "role_name": roles.first { $0.id == p.rolPropio ?? p.rol }?.nombre ?? NSNull(), "agent": p.agente ?? NSNull(),
         "allowed_agents": p.agentes ?? NSNull(), "is_active": p.activa, "created_at": "2026-05-01T09:00:00.123456",
         "effective_agent": p.agente ?? "main", "agent_shared": personas.count { ($0.agente ?? "main") == (p.agente ?? "main") } > 1,
         "own_agent": p.propio.map { ["id": $0.id, "state": $0.motivo == nil ? "ready" : "pending", "reason": $0.motivo ?? NSNull()] as [String: Any] } ?? NSNull()]
    }

    private func objeto(_ r: Rol) -> [String: Any] {
        ["id": r.id, "name": r.nombre, "builtin": r.deSerie, "adjusted": r.ajustado, "permissions": r.permisos,
         "people": personas.filter { ($0.rolPropio ?? $0.rol) == r.id }.count]
    }

    private var hogar: [String: Any] {
        ["id": "h-1", "name": "Casa", "agent": "main", "notify_client_id": avisos ?? NSNull(), "timezone": zona]
    }

    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        switch op {
        case .me, .meUpdate:
            if let a = cuerpo["notify_client_id"] { misAvisos = a as? String }
            let p = personas[0]
            return RespuestaSimulada(200, [
                "user": ["id": p.id, "username": p.usuario, "display_name": p.nombre, "role": p.rol, "role_id": p.rolPropio ?? NSNull() as Any],
                "scopes": ["conversations:read", "conversations:write", "home:admin", "home:announce", "home:control", "home:read", "tools:provide"],
                "home": ["id": "h-1", "name": "Casa"], "device": ["id": DispositivosSimulados.este, "name": "MacBook Air"],
                "permissions": permisos(de: p), "notify_client_id": misAvisos ?? NSNull() as Any, "features": ["conversation_archive", "conversation_delete", "own_password", "attachments"],
                "attachment_limits": ["image_bytes": 250_000, "image_side": 1200, "pdf_bytes": 5 << 20, "text_bytes": 256 << 10, "count": 4, "total_bytes": 6 << 20],
            ])
        case .myPassword:
            // The stand-in's only wrong password.
            if (cuerpo["current_password"] as? String ?? "").count < 8 { return .error(403, "invalid_current_password") }
            return RespuestaSimulada(204)
        case .home: return RespuestaSimulada(200, hogar)
        case .homeUpdate:
            if let a = cuerpo["notify_client_id"] { avisos = a as? String }
            if let z = cuerpo["timezone"] as? String { zona = z }
            return RespuestaSimulada(200, hogar)
        case .conversationAgents: return RespuestaSimulada(200, ["agents": agentes, "default": "main"])
        case .agentModels: return RespuestaSimulada(200, ["default": "modelo-diario", "models": ["modelo-diario", "modelo-grande"]])
        case .users: return RespuestaSimulada(200, personas.map(objeto))
        case .userCreate: return crear(cuerpo)
        case .userUpdate, .userDelete, .userPassword, .userAgentRetry:
            guard let i = personas.firstIndex(where: { $0.id == id }) else { return .error(404, "not_found") }
            return cambiar(i, op, cuerpo)
        case .roles:
            return RespuestaSimulada(200, [
                "permissions": Self.permisos.map { ["id": $0.id, "group": $0.grupo, "label": $0.nombre, "hint": $0.pista, "requires": $0.requiere ?? NSNull()] as [String: Any] },
                "roles": roles.map(objeto),
            ])
        case .roleCreate:
            let nombre = cuerpo["name"] as? String ?? ""
            if roles.contains(where: { $0.nombre.lowercased() == nombre.lowercased() }) { return .error(409, "role_name_taken") }
            siguiente += 1
            roles.append(Rol(id: "r-\(siguiente)", nombre: nombre, permisos: cuerpo["permissions"] as? [String] ?? []))
            return RespuestaSimulada(201, objeto(roles[roles.count - 1]))
        case .roleUpdate, .roleDelete:
            guard let i = roles.firstIndex(where: { $0.id == id }) else { return .error(404, "role_not_found") }
            return cambiarRol(i, borra: op == .roleDelete, cuerpo)
        default: return nil
        }
    }

    private mutating func crear(_ c: [String: Any]) -> RespuestaSimulada {
        let usuario = c["username"] as? String ?? ""
        if personas.contains(where: { $0.usuario.lowercased() == usuario.lowercased() }) { return .error(409, "username_taken") }
        guard (c["password"] as? String ?? "").count >= 8, c["own_agent"] != nil || c["allowed_agents"] != nil else {
            return RespuestaSimulada(422, ["detail": [[String: String]]()])
        }
        siguiente += 1
        var p = Persona(id: "u-\(siguiente)", usuario: usuario, nombre: c["display_name"] as? String ?? usuario,
                        rol: c["role"] as? String ?? "member", rolPropio: c["role_id"] as? String,
                        agente: c["agent"] as? String, agentes: c["allowed_agents"] as? [String])
        if let suyo = c["own_agent"] as? [String: Any] {
            let a = suyo["id"] as? String ?? usuario
            (p.agente, p.agentes, p.propio) = (a, [a], (a, nil))
        }
        personas.append(p)
        return RespuestaSimulada(201, objeto(p))
    }

    private mutating func cambiar(_ i: Int, _ op: WireGatewayOp, _ c: [String: Any]) -> RespuestaSimulada {
        var p = personas[i]
        let ultimo = p.rol == "owner" && personas.count { $0.rol == "owner" && $0.activa } == 1
        switch op {
        case .userDelete:
            if ultimo { return .error(409, "last_owner") }
            personas.remove(at: i)
            return RespuestaSimulada(204)
        case .userPassword: return .error(403, "others_credential")
        case .userAgentRetry:
            personas[i].propio?.motivo = nil
        default:
            if c["role"] != nil, p.id == Self.yo { return .error(409, "own_role") }
            if ultimo, c["role"] as? String ?? "owner" != "owner" || c["is_active"] as? Bool == false { return .error(409, "last_owner") }
            if p.rol == "owner", let r = c["role"] as? String, r != "owner", c["allowed_agents"] == nil { return .error(422, "choose_agents") }
            if let n = c["display_name"] as? String { p.nombre = n }
            if let r = c["role"] as? String { (p.rol, p.rolPropio) = (r, c["role_id"] as? String) }
            if let a = c["allowed_agents"] { p.agentes = a as? [String] }
            if let a = c["agent"] { p.agente = a as? String }
            if let a = c["is_active"] as? Bool { p.activa = a }
            personas[i] = p
        }
        return RespuestaSimulada(200, objeto(personas[i]))
    }

    private mutating func cambiarRol(_ i: Int, borra: Bool, _ c: [String: Any]) -> RespuestaSimulada {
        let r = roles[i]
        if r.id == "owner" { return .error(403, "owner_only") }
        if borra {
            if r.deSerie {
                roles[i].permisos = r.id == "member" ? Self.deMiembro : Self.permisos.map(\.id).filter { $0 != "roles" }
                roles[i].ajustado = false
                return RespuestaSimulada(200, objeto(roles[i]))
            }
            if personas.contains(where: { $0.rolPropio == r.id }) { return .error(409, "role_in_use") }
            roles.remove(at: i)
            return RespuestaSimulada(204)
        }
        if let n = c["name"] as? String { roles[i].nombre = n }
        if let p = c["permissions"] as? [String] {
            roles[i].permisos = p
            roles[i].ajustado = r.deSerie
        }
        return RespuestaSimulada(200, objeto(roles[i]))
    }
}
