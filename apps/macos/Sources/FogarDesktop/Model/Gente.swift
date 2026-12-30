import FogarWire
import Foundation

// The people of the home and their roles: what the gateway sends, who may touch whom and what a
// change sends. The gateway decides; this only keeps the app from offering what it would refuse.

/// A person as `users` sends them. `allowed_agents` nil: all of them.
nonisolated struct Persona: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let username: String
    let display_name: String
    /// `owner`, `admin`, `member`; with a role of this home's own, `member` and its `role_id`.
    let role: String
    let role_id: String?
    let agent: String?
    let allowed_agents: [String]?
    let is_active: Bool
    let own_agent: AgentePropio?
    /// Who really attends them (theirs, or the home's), and whether it attends someone else too.
    let effective_agent: String?
    let agent_shared: Bool?

    var rol: String { role_id ?? role }

    /// What goes beside their name in the list.
    var nota: String {
        if !is_active { return "Desactivada" }
        if let a = own_agent { return a.listo ? "Agente propio" : a.enMarcha ? "Preparando su agente…" : "Su agente necesita atención" }
        guard let a = allowed_agents else { return "Todos los agentes" }
        return a.isEmpty ? "Ningún agente" : a.joined(separator: ", ")
    }
}

/// The agent Fogar made for one person, without a terminal.
nonisolated struct AgentePropio: Decodable, Equatable, Sendable {
    let id: String
    let state: String
    let reason: String?

    var listo: Bool { state == "ready" }
    /// Being made without anyone's help: worth looking again.
    var enMarcha: Bool { !listo && (reason == nil || reason == "no_admin") }

    var frase: String {
        if listo { return "Listo" }
        return switch reason {
        case nil: "Preparándolo. Hasta que esté listo no puede hablar con él."
        case "name_taken": "OpenClaw ya tenía un agente con ese nombre y Fogar no lo toca. Borra a esta persona y añádela con otro nombre de agente."
        case "agent_changed": "Alguien lo ha cambiado en OpenClaw y ya no está cerrado del todo. No puede hablar con él hasta que lo vuelvas a cerrar."
        case "workspace_changed": "En OpenClaw tiene otra carpeta y ya no es seguro que sea el suyo. Devuélvesela allí, o borra ese agente, y reintenta."
        case "agent_missing": "Alguien lo ha quitado de OpenClaw. Reintenta para crearlo otra vez."
        case "not_closed": "OpenClaw le da más herramientas de las permitidas, así que no se activa."
        case "no_admin": "OpenClaw no deja a Fogar crear agentes. Dale ese permiso y seguirá solo."
        case "no_model": "OpenClaw no tiene un modelo por defecto. Ponle uno y reintenta."
        case "config_rejected": "OpenClaw ha rechazado el agente. Mira sus registros y reintenta."
        case "unsupported": "Este OpenClaw no permite añadir agentes así. Actualízalo, o añade antes uno en OpenClaw."
        default: "No se ha podido preparar. Reintenta."
        }
    }
}

nonisolated struct PermisoRol: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let group: String
    let label: String
    let hint: String?
    /// Useless without that other one.
    let requires: String?
}

nonisolated struct Rol: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let builtin: Bool
    /// A built-in one that is not as it came.
    let adjusted: Bool
    let permissions: [String]
}

nonisolated struct Roles: Decodable, Equatable, Sendable {
    var permissions: [PermisoRol] = []
    var roles: [Rol] = []

    subscript(id: String) -> Rol? { roles.first { $0.id == id } }

    /// Their groups in the gateway's order.
    var grupos: [(nombre: String, permisos: [PermisoRol])] {
        var g: [(nombre: String, permisos: [PermisoRol])] = []
        for p in permissions {
            if let i = g.firstIndex(where: { $0.nombre == p.group }) { g[i].permisos.append(p) } else { g.append((p.group, [p])) }
        }
        return g
    }

    /// Each role with who has it. Someone whose role is gone is shown as what they are: a plain member.
    func conGente(_ personas: [Persona]) -> [(rol: Rol, gente: [Persona])] {
        roles.map { r in (r, personas.filter { $0.rol == r.id || r.id == "member" && self[$0.rol] == nil }) }
    }

    /// Gives or takes one away; without it go the ones that need it. The result is in the gateway's order.
    func alternar(_ ids: [String], _ id: String, _ si: Bool) -> [String] {
        var quedan = Set(ids)
        if si { quedan.insert(id) } else { quedan.remove(id) }
        while let sobra = permissions.first(where: { p in quedan.contains(p.id) && p.requires.map { !quedan.contains($0) } ?? false }) {
            quedan.remove(sobra.id)
        }
        return permissions.map(\.id).filter(quedan.contains)
    }

    /// What a new role starts with: that one's, but only what this account can give.
    func partir(de id: String, _ alcance: Alcance) -> [String] {
        permissions.map(\.id).filter { self[id]?.permissions.contains($0) == true && alcance.puedeDar($0) }
    }

    /// «Gana: … Pierde: …», or that nothing changes.
    @MainActor func diferencia(_ antes: [String], _ ahora: [String]) -> String {
        func nombres(_ ids: [String], sin otros: [String]) -> String {
            Textos.enumerar(permissions.filter { ids.contains($0.id) && !otros.contains($0.id) }.map { $0.label.prefix(1).lowercased() + $0.label.dropFirst() })
        }
        let (gana, pierde) = (nombres(ahora, sin: antes), nombres(antes, sin: ahora))
        let frases = [gana.isEmpty ? nil : "Gana: \(gana).", pierde.isEmpty ? nil : "Pierde: \(pierde)."].compactMap(\.self)
        return frases.isEmpty ? "Puede lo mismo que ahora." : frases.joined(separator: "\n")
    }
}

/// Who I am for the gateway (`me`).
nonisolated struct Yo: Decodable, Equatable, Sendable {
    struct Usuario: Decodable, Equatable, Sendable {
        let id: String
        let role: String
        let role_id: String?
    }

    struct Aparato: Decodable, Equatable, Sendable { let id: String }

    let user: Usuario
    let device: Aparato?
    let permissions: [String]?
    /// What this session may do at most; it keeps the ones it signed in with.
    let scopes: [String]?
    let notify_client_id: String?
    /// What this gateway can do that an older one cannot; nil in one from before this list.
    let features: [String]?
    let attachment_limits: LimitesAdjuntos?

    /// The role gives `permiso`, but this session is from before `alcance` existed: signing in once
    /// more brings it. False too when it cannot be told: an older gateway, or a role other than the
    /// owner's (the only one nobody adjusts) without `roles` to look at.
    func faltaEnSesion(_ permiso: String, alcance: String, roles: Roles?) -> Bool {
        guard let scopes, !scopes.contains(alcance), permissions?.contains(permiso) == false else { return false }
        return user.role == "owner" || roles?[user.role_id ?? user.role]?.permissions.contains(permiso) == true
    }
}

/// Who is looking and what they may touch: the gateway's rules (`home_routes.py`, `role_routes.py`).
nonisolated struct Alcance: Equatable, Sendable {
    let yo: String
    /// Only an owner touches an owner: the one rule a permission does not tell.
    let dueno: Bool
    let permisos: Set<String>
    /// The agents I may use; nil, all.
    let agentes: [String]?
    let roles: Roles
    /// What my role has. `permisos` is what this session may use: one from before a permission existed
    /// lacks it, and still the gateway lets me give it (`held`). nil: not known, the session's.
    var deMiRol: [String]?

    func tiene(_ p: String) -> Bool { permisos.contains(p) }
    func puedeDar(_ p: String) -> Bool { dueno || deMiRol?.contains(p) ?? permisos.contains(p) }

    private func llega(_ r: Rol?) -> Bool { dueno || r?.permissions.allSatisfy(puedeDar) ?? false }

    /// Nobody touches who can do more than they do; an owner, only another owner.
    func toca(_ p: Persona) -> Bool {
        if dueno || p.id == yo { return true }
        guard p.role != "owner", llega(roles[p.rol]) else { return false }
        guard let mios = agentes else { return true }
        return p.allowed_agents?.allSatisfy { $0 == p.own_agent?.id || mios.contains($0) } ?? false
    }

    /// An administrator loses the role, the access or the account only by an owner's hand.
    func quita(_ p: Persona) -> Bool { p.id != yo && toca(p) && (dueno || p.role != "admin") }

    /// The key of another person's device lets in as them: only the home's own and mine.
    func cambiaClave(_ a: AparatoHogar) -> Bool { a.user_id == nil || a.user_id == yo }

    /// The roles I can give; without the permission for roles, only the plain member's to someone new.
    var daRoles: [Rol] {
        roles.roles.filter { $0.id == "owner" ? dueno : llega($0) && (tiene("roles") || $0.id == "member") }
    }

    /// The roles this person can be moved to: the same rule for the list, its menu and their page.
    /// The last owner needs none of its own: only another owner touches an owner.
    func destinos(_ p: Persona) -> [Rol] {
        guard tiene("people"), tiene("roles"), quita(p) else { return [] }
        // Who has an agent of their own cannot be an owner, who has them all.
        return daRoles.filter { $0.id != p.rol && ($0.id != "owner" || p.own_agent == nil) }
    }

    func edita(_ r: Rol, mio: String?) -> Bool {
        tiene("roles") && r.id != "owner" && r.id != mio && llega(r) && (dueno || r.id != "admin")
    }

    /// Why this permission cannot be given now; nil, it can.
    func bloqueo(_ p: PermisoRol, con ids: [String]) -> String? {
        if !puedeDar(p.id) { return "Tú no lo tienes: no lo puedes dar" }
        guard let r = p.requires, !ids.contains(r) else { return nil }
        return "Necesita «\(roles.permissions.first { $0.id == r }?.label ?? r)»"
    }
}

/// What someone may talk to, while it is being edited.
nonisolated enum AgentesElegidos: Equatable, Sendable {
    /// Nobody chose yet: never sent as «all».
    case sinElegir
    case todos
    case solo([String])
    /// One of their own, made by Fogar (only for someone new).
    case propio

    init(_ a: [String]?) { self = a.map(Self.solo) ?? .todos }
}

/// A person's page while it is being edited.
nonisolated struct BorradorPersona: Equatable, Sendable {
    var nombre = ""
    var rol = "member"
    var agentes = AgentesElegidos.sinElegir
    /// Which of them attends them.
    var atiende: String?

    init() {}
    init(_ p: Persona) {
        nombre = p.display_name
        rol = p.rol
        agentes = AgentesElegidos(p.allowed_agents)
        atiende = p.agent
    }

    var nombreLimpio: String { nombre.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// My changes over what the gateway has now: what another person changed meanwhile stays.
    func sobre(_ nueva: Self, desde base: Self) -> Self {
        var r = nueva
        if nombre != base.nombre { r.nombre = nombre }
        if rol != base.rol { r.rol = rol }
        if agentes != base.agentes || atiende != base.atiende { (r.agentes, r.atiende) = (agentes, atiende) }
        return r
    }

    mutating func pasar(a nuevo: String, base: Self?) {
        if let base, nuevo == base.rol {
            (rol, agentes, atiende) = (base.rol, base.agentes, base.atiende)
            return
        }
        // An owner had them all: who stops being one gets them chosen again.
        if rol == "owner", nuevo != "owner" { agentes = .sinElegir }
        if nuevo == "owner" { (agentes, atiende) = (.todos, nil) }
        rol = nuevo
    }

    mutating func marcar(_ agente: String, _ si: Bool, orden: [String]) {
        var antes: [String] = if case .solo(let a) = agentes { a } else { [] }
        antes.removeAll { $0 == agente }
        if si { antes.append(agente) }
        let ahora = orden.filter(antes.contains)
        agentes = .solo(ahora)
        // Always one of them: the gateway refuses anything else.
        if !(atiende.map(ahora.contains) ?? false) { atiende = ahora.first }
    }

    /// What is missing in the agents' box, or nil.
    func faltanAgentes(_ roles: Roles, base: Self?) -> String? {
        guard rol != "owner", roles[rol]?.permissions.contains("chat") == true else { return nil }
        if agentes == .sinElegir { return "Elige qué agentes puede usar" }
        if agentes == .solo([]), base.map({ $0.agentes != agentes || $0.rol != rol }) ?? true { return "Marca al menos uno" }
        return nil
    }

    /// The body of `user_update`: only what I changed.
    func cambios(desde base: Self, _ roles: Roles) -> [String: Any] {
        var c: [String: Any] = [:]
        if nombreLimpio != base.nombreLimpio { c["display_name"] = nombreLimpio }
        if rol != base.rol, let r = roles[rol] { c.merge(Self.comoRol(r)) { $1 } }
        if agentes != base.agentes || atiende != base.atiende { c.merge(cuerpoAgentes) { $1 } }
        return c
    }

    /// The body of `user_create`, without the password.
    func alta(usuario: String, nombreAgente: String, modelo: String?, _ roles: Roles) -> [String: Any] {
        var c: [String: Any] = ["username": usuario, "display_name": nombreLimpio]
        if let r = roles[rol] { c.merge(Self.comoRol(r)) { $1 } }
        if rol == "owner" {
            c["allowed_agents"] = NSNull()
        } else if agentes == .propio {
            guard roles[rol]?.permissions.contains("chat") == true else {
                c["allowed_agents"] = [String]()
                return c
            }
            var suyo: [String: Any] = [:]
            if !nombreAgente.isEmpty { suyo["id"] = nombreAgente }
            if let modelo { suyo["model"] = modelo }
            c["own_agent"] = suyo
        } else { c.merge(cuerpoAgentes) { $1 } }
        return c
    }

    /// Nobody chose: none, never all (a role without chat does not ask).
    private var cuerpoAgentes: [String: Any] {
        switch agentes {
        case .todos: ["allowed_agents": NSNull()]
        case .solo(let a): ["allowed_agents": a, "agent": a.isEmpty ? NSNull() : (atiende ?? a[0]) as Any]
        case .sinElegir, .propio: ["allowed_agents": [String]()]
        }
    }

    /// Someone to another role and nothing else, as their page would send it: who stops being an owner carries their agents.
    static func mover(_ p: Persona, a rol: String, _ roles: Roles) -> [String: Any] {
        let base = Self(p)
        var b = base
        b.pasar(a: rol, base: base)
        return b.cambios(desde: base, roles)
    }

    static func comoRol(_ r: Rol) -> [String: Any] {
        // An owner has them all, and the gateway refuses one who keeps a limit.
        r.id == "owner" ? ["role": r.id, "role_id": NSNull(), "allowed_agents": NSNull()]
            : r.builtin ? ["role": r.id, "role_id": NSNull()] : ["role": "member", "role_id": r.id]
    }

    static func usuarioVale(_ u: String) -> Bool { u.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\-]{0,63}/) != nil }
    /// 8 characters for the gateway; 1024 bytes for the agent, which would not sign in with a longer one.
    static func claveVale(_ c: String) -> Bool { c.unicodeScalars.count >= 8 && c.utf8.count <= 1024 }
}

/// A role's page while it is being edited.
nonisolated struct BorradorRol: Equatable, Sendable {
    var nombre = ""
    var permisos: [String] = []

    var nombreLimpio: String { nombre.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// As `BorradorPersona.sobre`. The permissions travel whole, so mine go one by one over the new ones.
    func sobre(_ nuevo: Self, desde base: Self, _ roles: Roles) -> Self {
        var r = nuevo
        if nombre != base.nombre { r.nombre = nombre }
        for p in base.permisos where !permisos.contains(p) { r.permisos = roles.alternar(r.permisos, p, false) }
        for p in permisos where !base.permisos.contains(p) { r.permisos = roles.alternar(r.permisos, p, true) }
        return r
    }

    /// The body of `role_update`: only what I changed.
    func cambios(desde base: Self) -> [String: Any] {
        var c: [String: Any] = [:]
        if nombreLimpio != base.nombreLimpio { c["name"] = nombreLimpio }
        if Set(permisos) != Set(base.permisos) { c["permissions"] = permisos }
        return c
    }
}

nonisolated struct ModelosAgente: Decodable, Equatable, Sendable {
    let `default`: String?
    let models: [String]
}

nonisolated struct AgentesConversacion: Decodable, Equatable, Sendable {
    let agents: [String]
    let `default`: String?
}

nonisolated struct Hogar: Decodable, Equatable, Sendable {
    let agent: String?
    let notify_client_id: String?
}

extension Textos {
    /// Why the gateway said no to a change on people, roles or devices. These codes come with a 403
    /// or a 409, so they go before what `FalloPasarela` says of the number alone.
    nonisolated static func motivoGente(_ f: FalloPasarela) -> String {
        guard case .rechazado(let estado, let codigo) = f else { return f.texto }
        return switch codigo {
        case "last_owner": "Es el último dueño: el hogar siempre tiene uno. Haz dueño a otra persona antes."
        case "owner_only": "Eso solo lo puede hacer un dueño."
        case "username_taken": "Ya hay alguien que entra con ese usuario."
        case "agents_not_yours": "Solo puedes dar agentes que tú tengas."
        case "permissions_not_yours": "Incluye permisos que tú no tienes."
        case "beyond_you": "Puede algo que tú no: que lo haga un dueño o alguien que pueda lo mismo."
        case "own_role": "Tu propio rol lo cambia otra persona."
        case "own_agents": "Tus propios agentes los cambia otra persona."
        case "choose_agents": "Elige qué agentes puede usar."
        case "agent_required": "Elige cuál de sus agentes le atiende."
        case "agent_not_allowed": "El agente que le atiende tiene que ser uno de los que puede usar."
        case "agent_is_personal": "Ese agente es de otra persona: no se puede dar a nadie más."
        case "agent_name_taken": "Ya hay un agente con ese nombre en OpenClaw. Ponle otro nombre al suyo."
        case "model_not_found": "OpenClaw ya no usa ese modelo. Elige otro."
        case "own_agent_only": "Tiene un agente propio sin terminal: no puede usar además otros ni ser dueño."
        case "owner_has_all_agents": "Un dueño los tiene todos: no se le puede limitar."
        case "user_changed": "Alguien acaba de cambiar a esta persona. Mira cómo ha quedado y prueba otra vez."
        case "device_changed": "Alguien acaba de cambiar este dispositivo. Mira cómo ha quedado y prueba otra vez."
        case "role_changed": "Alguien acaba de cambiar ese rol. Mira cómo ha quedado y prueba otra vez."
        case "role_not_found": "Ese rol ya no existe."
        case "role_name_taken": "Ya hay un rol con ese nombre."
        case "role_in_use": "Hay gente con ese rol: pásala antes a otro."
        case "too_many_roles": "Hay demasiados roles: borra alguno que no uses."
        case "invalid_notify_device": "Ese dispositivo ya no puede recibir avisos. Elige otro."
        case "invalid_tool": "Esa herramienta no se puede cambiar."
        case "family_not_found": "Fogar ya no conoce eso."
        case "family_not_allowed": "Solo lo puede ofrecer un dispositivo del hogar, no el de una persona."
        case "device_cannot_provide": "Este dispositivo no puede ofrecerlo: está desactivado o no ofrece herramientas."
        case "profile_conflict": "Esa persona ya tiene otro perfil de este tipo en el dispositivo. Déjalo antes sin enlazar."
        case "profile_not_found": "Ese perfil ya no está en el dispositivo."
        case "invalid_user": "Esa persona no puede tener un perfil en este dispositivo."
        case "scope_not_allowed": "Ese dispositivo no puede tener ese permiso."
        case "invalid_current_password": "Esa no es tu contraseña actual."
        case "others_credential": "La contraseña y las claves de cada persona solo las cambia ella."
        case "password_unchanged": "Es la misma que tenías. Elige otra."
        case "insecure_transport": "La conexión con Fogar no es segura: por ella no se envían contraseñas."
        default: estado == 422 ? "Fogar no acepta alguno de los datos. Revísalos." : f.texto
        }
    }
}
