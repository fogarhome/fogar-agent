import FogarWire
import Foundation

// The devices of the home: what the gateway sends, the form of one and what a change sends, and
// what a pairing code grants.

nonisolated struct AparatoHogar: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    /// The first characters of its key's hash: tells one key from another without showing it.
    let key_fp: String
    let is_active: Bool
    let client_type: String?
    let default_agent: String?
    let allowed_agents: [String]?
    /// nil: the home's own; otherwise a person's session.
    let user_id: String?
    let scopes: [String]?
    let created_at: String?
    /// What it says it can do, in its own words.
    let capabilities: [String]?
    let last_seen_at: String?
    let connected: Bool?
    let connected_since: String?
    let stt_language: String?
    let stt_vad_thold: Double?
    let tts_voice: String?
    let tts_speed: Double?
    let output_mode: [String]?
    let silence_timeout_s: Double?
    let push_enabled: Bool?
    let tool_calls_enabled: Bool?
    /// Only when it is read alone.
    let tools: Herramientas?

    struct Herramientas: Decodable, Equatable, Sendable {
        struct Una: Decodable, Equatable, Identifiable, Sendable {
            let name: String
            let enabled: Bool?
            /// It asks first, and then Fogar never offers it to an agent.
            let confirm: Bool?
            var id: String { name }
        }

        let family: String?
        /// It is there to answer now.
        let online: Bool?
        let tools: [Una]
    }

    var tipo: String { Self.tipos.first { $0.id == client_type }?.nombre ?? "Sin tipo" }

    static let tipos: [(id: String, nombre: String)] = [
        ("ha", "Home Assistant"), ("esp32", "Altavoz"), ("web", "Web"), ("app", "App"), ("screen", "Pantalla"),
    ]
    static let salidas: [(id: String, nombre: String)] = [("audio", "Voz"), ("text", "Texto"), ("status", "Avisos de estado")]

    /// «Voz y texto»; nil when nobody said.
    var reproduce: String? {
        let n = Self.salidas.filter { output_mode?.contains($0.id) == true }.map(\.nombre)
        return n.isEmpty ? nil : n.enumerated().map { $0 == 0 ? $1 : $1.lowercased() }.joined(separator: " y ")
    }
}

/// The answer that carries a new key, the only time it exists: apart from `AparatoHogar`, so a key never
/// lands in the list that stays in memory.
nonisolated struct ClaveNueva: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let client_key: String
}

nonisolated struct MiAparato: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let client_type: String?
    let last_seen_at: String?
    let is_active: Bool?
    let current: Bool?
}

nonisolated struct FamiliaHogar: Decodable, Equatable, Sendable {
    let family: String
    let device_id: String?
    /// true: someone chose its device; false: it was the first to offer it.
    let assigned: Bool?
    var nombre: String { Self.nombre(family) }
    static func nombre(_ f: String) -> String { f == "tv" ? "La tele" : f.capitalized }
}

/// One call of an agent to a tool: never its arguments nor its result.
nonisolated struct LlamadaHerramienta: Decodable, Equatable, Identifiable, Sendable {
    struct Quien: Decodable, Equatable, Sendable { let name: String? }
    let id: Int
    let at: String?
    let tool: String
    let outcome: String
    let ms: Int?
    /// nil: it is gone.
    let device: Quien?
    let user: Quien?

    /// «Tele del salón, para Marta».
    var donde: String { (device?.name ?? "Un dispositivo que ya no está") + (user?.name.map { ", para \($0)" } ?? "") }

    var resultado: String {
        switch outcome {
        case "ok": "Hecho"
        case "not_allowed": "No permitido"
        case "device_offline": "Dispositivo sin conexión"
        case "timeout": "Sin respuesta a tiempo"
        case "invalid_args": "Petición no válida"
        case "device_error": "Error del dispositivo"
        case "device_busy": "Dispositivo ocupado"
        case "fogar_unavailable": "Fogar no disponible"
        case "orchestrator_disconnected": "OpenClaw se cayó"
        default: "No salió bien"
        }
    }
}

nonisolated struct PerfilAparato: Decodable, Equatable, Identifiable, Sendable {
    struct Quien: Decodable, Equatable, Sendable { let id: String?; let name: String? }
    let id: String
    let label: String?
    /// false: the device no longer has it, and it is kept.
    let present: Bool?
    let user: Quien?
}

/// A device's page while it is being edited: numbers as they are typed, with a comma.
nonisolated struct BorradorAparato: Equatable, Sendable {
    var nombre, tipo, agente, voz, idioma, umbral, velocidad, permitidos, silencio: String
    var salidas: Set<String>
    var push, veHerramientas: Bool
    var scopes: Set<String>

    static let controlaCasa = "home:control", ofreceHerramientas = "tools:provide", puente = "homeassistant:bridge"
    private static let soloHA: Set<String> = [puente, "home:announce"]

    init(_ a: AparatoHogar) {
        nombre = a.name
        tipo = a.client_type ?? ""
        agente = a.default_agent ?? ""
        voz = a.tts_voice ?? ""
        idioma = a.stt_language ?? ""
        umbral = Self.escrito(a.stt_vad_thold)
        velocidad = Self.escrito(a.tts_speed)
        permitidos = a.allowed_agents?.joined(separator: ", ") ?? ""
        silencio = Self.escrito(a.silence_timeout_s)
        salidas = Set(a.output_mode ?? [])
        push = a.push_enabled ?? true
        veHerramientas = a.tool_calls_enabled ?? false
        scopes = Set(a.scopes ?? [])
    }

    /// «Ofrece herramientas» was switched on by choosing «Pantalla», not by hand.
    private var porPantalla = false

    /// As when pairing: a screen of the home offers its tools unless told otherwise. Another type takes
    /// back what that choice switched on. A person's cannot be given more than it asked for on entering.
    mutating func elige(tipo t: String, delHogar: Bool) {
        if t == "screen", delHogar, scopes.insert(Self.ofreceHerramientas).inserted { porPantalla = true }
        if t != "screen", porPantalla { scopes.remove(Self.ofreceHerramientas); porPantalla = false }
        tipo = t
    }

    var conectaLaCasa: Bool { tipo == "ha" && scopes.contains(Self.puente) }
    /// The gateway takes the bridge from a device of the home that stops being Home Assistant, for good.
    func pierdeLaCasa(desde b: Self) -> Bool { b.conectaLaCasa && tipo != "ha" }

    private static func escrito(_ n: Double?) -> String {
        n.map { ($0 == $0.rounded() ? String(Int($0)) : String($0)).replacingOccurrences(of: ".", with: ",") } ?? ""
    }

    private static func numero(_ t: String) -> Double? {
        Double(t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")).flatMap { $0.isFinite ? $0 : nil }
    }

    private static func limpio(_ t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var listaPermitidos: [String]? {
        let l = permitidos.split(separator: ",").map { Self.limpio(String($0)).lowercased() }.filter { !$0.isEmpty }
        return l.isEmpty ? nil : l
    }

    enum Dato: Hashable { case nombre, voz, idioma, umbral, velocidad, silencio, agente }

    /// What is wrong, by field, only in what I changed: a value the gateway already has is not my mistake.
    func errores(desde b: Self) -> [Dato: String] {
        var e: [Dato: String] = [:]
        if !(1...200).contains(Self.limpio(nombre).count) { e[.nombre] = "Pon un nombre de hasta 200 letras" }
        if voz != b.voz, Self.limpio(voz).isEmpty { e[.voz] = "Pon el nombre de una voz" }
        if idioma != b.idioma, Self.limpio(idioma).isEmpty { e[.idioma] = "Pon un idioma, por ejemplo «es»" }
        if umbral != b.umbral, !(Self.numero(umbral).map { (0...1).contains($0) } ?? false) { e[.umbral] = "Un número de 0 a 1" }
        if velocidad != b.velocidad, !(Self.numero(velocidad).map { $0 > 0 && $0 <= 10 } ?? false) { e[.velocidad] = "Un número mayor que 0 y hasta 10" }
        if silencio != b.silencio, !(Self.numero(silencio).map { $0 > 0 && $0 <= 86_400 } ?? false) { e[.silencio] = "Un número de segundos mayor que 0" }
        if agente != b.agente || permitidos != b.permitidos, !agente.isEmpty, let l = listaPermitidos, !l.contains(agente.lowercased()) {
            e[.agente] = "Tiene que estar entre los agentes permitidos"
        }
        return e
    }

    /// The body of `device_update`: only what I changed. The scopes travel whole.
    func cambios(desde b: Self) -> [String: Any] {
        var c: [String: Any] = [:]
        func texto(_ clave: String, _ k: KeyPath<Self, String>, nulo: Bool = false) {
            let v = Self.limpio(self[keyPath: k])
            if v != Self.limpio(b[keyPath: k]) { c[clave] = nulo && v.isEmpty ? NSNull() : v as Any }
        }
        func numero(_ clave: String, _ k: KeyPath<Self, String>) {
            if self[keyPath: k] != b[keyPath: k], let n = Self.numero(self[keyPath: k]) { c[clave] = n }
        }
        texto("name", \.nombre)
        texto("client_type", \.tipo, nulo: true)
        texto("default_agent", \.agente, nulo: true)
        texto("tts_voice", \.voz)
        texto("stt_language", \.idioma)
        numero("stt_vad_thold", \.umbral)
        numero("tts_speed", \.velocidad)
        numero("silence_timeout_s", \.silencio)
        if listaPermitidos != b.listaPermitidos { c["allowed_agents"] = listaPermitidos ?? NSNull() as Any }
        if salidas != b.salidas { c["output_mode"] = salidas.isEmpty ? NSNull() : AparatoHogar.salidas.map(\.id).filter(salidas.contains) as Any }
        if push != b.push { c["push_enabled"] = push }
        if veHerramientas != b.veHerramientas { c["tool_calls_enabled"] = veHerramientas }
        // The Home Assistant ones fall by themselves with another type, and the gateway refuses them there.
        if scopes != b.scopes { c["scopes"] = (tipo == "ha" ? scopes : scopes.subtracting(Self.soloHA)).sorted() }
        return c
    }

    /// My changes over what the gateway has now (`BorradorPersona.sobre`).
    func sobre(_ nuevo: Self, desde b: Self) -> Self {
        var r = nuevo
        func mio<V: Equatable>(_ k: WritableKeyPath<Self, V>) { if self[keyPath: k] != b[keyPath: k] { r[keyPath: k] = self[keyPath: k] } }
        mio(\.nombre); mio(\.tipo); mio(\.agente); mio(\.voz); mio(\.idioma); mio(\.umbral); mio(\.velocidad)
        mio(\.permitidos); mio(\.silencio); mio(\.salidas); mio(\.push); mio(\.veHerramientas)
        r.scopes = nuevo.scopes.subtracting(b.scopes.subtracting(scopes)).union(scopes.subtracting(b.scopes))
        if tipo != nuevo.tipo { r.porPantalla = porPantalla }
        return r
    }
}

/// What a pairing code lets the new device do. It always talks; it never administers.
nonisolated struct PermisosCodigo: Equatable, Sendable {
    var verHogar = false
    var controlar = false
    var herramientas = false
    var puente = false

    /// The body of `pairing_open`. The bridge always reads the home and speaks through it, and offers no tools.
    var plantilla: [String: Any] {
        var s = ["conversations:write"]
        if puente || verHogar { s.append("home:read") }
        if puente { s += ["homeassistant:bridge", "home:announce"] }
        if controlar { s.append("home:control") }
        if herramientas, !puente { s.append("tools:provide") }
        return puente ? ["client_type": "ha", "scopes": s] : ["scopes": s]
    }

    /// Nobody gives a device what they cannot do themselves (the gateway's `_SCOPE_GIVES`).
    /// By role, not by what this session may use (`Alcance.puedeDar`).
    static func puedeVerHogar(_ a: Alcance) -> Bool { ["house.view", "status"].allSatisfy(a.puedeDar) }
    static func puedeControlar(_ a: Alcance) -> Bool { ["house.view", "house.control"].allSatisfy(a.puedeDar) }
    static func puedePuente(_ a: Alcance) -> Bool { puedeVerHogar(a) && ["house.open", "house.announce"].allSatisfy(a.puedeDar) }

    /// Why it cannot be given; nil if it can. Without my role to look at, only the session is known.
    static func porque(_ a: Alcance?, _ puede: (Alcance) -> Bool) -> String? {
        guard let a else { return "Todavía no se sabe si lo puedes dar." }
        if puede(a) { return nil }
        return a.deMiRol == nil ? "Tu sesión no lo tiene. Si tu rol sí, cierra sesión y vuelve a entrar." : "Tu rol no lo tiene: no lo puedes dar."
    }
}

nonisolated struct Emparejamiento: Decodable, Sendable {
    let id: String
    let state: String
    /// Cancelled by wrong tries, not by a person.
    let burned: Bool?
    let client_id: String?
    let client_name: String?
    /// Only in the answer that opens it.
    let code: String?
}

extension Textos {
    /// The same wherever a device is taken away.
    static let quitarDispositivo = "Se desconecta ya y se pierden sus ajustes. Para volver, tendrá que entrar o emparejarse otra vez. No se puede deshacer."

    /// «Creado el 3 de septiembre de 2026 · huella ab12 cd34». `fresca`: whether the list could be read
    /// last time; if not, the key may be another by now.
    static func origen(_ a: AparatoHogar, fresca: Bool = true, zona: TimeZone = .current) -> String {
        let huella = "huella \(fresca ? "\(a.key_fp.prefix(4)) \(a.key_fp.dropFirst(4))" : "sin comprobar")"
        guard let d = fechaGateway(a.created_at) else { return huella.prefix(1).uppercased() + huella.dropFirst() }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zona
        return "Creado el \(dia(d, zona: zona)) de \(cal.component(.year, from: d)) · \(huella)"
    }

    /// The gateway's date; an old row comes without its zone, and is UTC.
    static func fechaGateway(_ s: String?) -> Date? { s.flatMap { fecha($0) ?? fecha($0 + "Z") } }

    /// «ahora», «hace 5 min», «hace 2 h», «ayer», «el lunes», «el 3 de noviembre».
    static func ultimaVez(_ s: String?, ahora: Date = Date(), zona: TimeZone = .current) -> String {
        guard let d = fechaGateway(s) else { return "nunca" }
        let seg = ahora.timeIntervalSince(d)
        let (dias, semana) = diasAtras(d, ahora: ahora, zona: zona)
        return switch dias {
        case ...0 where seg < 60: "ahora"
        case ...0 where seg < 3600: "hace \(Int(seg / 60)) min"
        case ...0: "hace \(Int(seg / 3600)) h"
        case 1: "ayer"
        case 2...6: "el \(semana)"
        default: "el \(dia(d, zona: zona))"
        }
    }

    /// «Conectado desde las 8:12», «desde ayer», «desde el lunes».
    static func conectado(_ a: AparatoHogar, ahora: Date = Date(), zona: TimeZone = .current) -> String {
        guard a.is_active else { return "Desactivado" }
        guard a.connected == true else { return "Sin sesión" }
        let que = "Conectado"
        guard let d = fechaGateway(a.connected_since) else { return que }
        let (dias, semana) = diasAtras(d, ahora: ahora, zona: zona)
        switch dias {
        case ...0:
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zona
            let c = cal.dateComponents([.hour, .minute], from: d)
            return "\(que) desde \(c.hour == 1 ? "la" : "las") \(c.hour ?? 0):\(String(format: "%02d", c.minute ?? 0))"
        case 1: return "\(que) desde ayer"
        case 2...6: return "\(que) desde el \(semana)"
        default: return "\(que) desde el \(dia(d, zona: zona))"
        }
    }

    private static func diasAtras(_ d: Date, ahora: Date, zona: TimeZone) -> (Int, String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zona
        let dias = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: ahora)).day ?? 0
        return (dias, ["domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado"][cal.component(.weekday, from: d) - 1])
    }

    /// «9:55».
    nonisolated static func reloj(_ segundos: Int) -> String {
        String(format: "%d:%02d", max(0, segundos) / 60, max(0, segundos) % 60)
    }
}
