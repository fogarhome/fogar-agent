import FogarWire
import Foundation

/// What Conexión says of the gateway while it runs: what fails, who is connected and what they do,
/// and what it has done since it was turned on.
extension Textos {
    /// «ayer, 23:10 · 4 min»
    static func corte(_ o: WireOutage, ahora: Date = Date(), calendario: Calendar = .current) -> String {
        let m = o.secs / 60
        let dura = m < 60 ? "\(m) min" : m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
        return "\(cuando(Date(timeIntervalSince1970: Double(o.at_ms) / 1000), ahora: ahora, calendario: calendario)) · \(dura)"
    }

    // MARK: What fails

    struct Averia: Equatable, Identifiable {
        let id: String
        let titulo: String
        let efecto: String
        let error: String?
    }

    /// The services that do not answer; one turned off on purpose is not a failure.
    static func averias(_ e: EstadoSistema?) -> [Averia] {
        func una(_ id: String, _ nombre: String, _ s: EstadoSistema.Servicio?, _ efecto: String) -> Averia? {
            guard let s, s.provider != "off", s.estado == .down || s.estado == .reconnecting else { return nil }
            return Averia(id: id, titulo: nombre + (s.estado == .reconnecting ? " se está reconectando" : " no responde"), efecto: efecto,
                          error: s.last_error.flatMap { $0.isEmpty ? nil : "Último error: \($0)" })
        }
        let s = e?.services
        return [una("orchestrator", "OpenClaw", s?.orchestrator, "Nadie recibe respuesta hasta que vuelva."),
                una("stt", "La transcripción", s?.stt, "Los dispositivos no pueden hablarle por voz; por texto, sí."),
                una("tts", "La voz", s?.tts, "Las respuestas salen en texto hasta que vuelva.")].compactMap { $0 }
    }

    /// The gateway tries by itself, and how many times it has.
    static func reintentos(_ n: Int?) -> String {
        guard let n, n > 0 else { return "El gateway lo reintenta solo." }
        return "El gateway lo reintenta solo, cada vez más espaciado: lleva \(n) \(n == 1 ? "intento" : "intentos")."
    }

    // MARK: Who is connected

    /// «45 s», «12 min», «4 h 12 min», «3 d 4 h».
    static func tiempo(_ segundos: Double) -> String {
        let s = Int(max(0, min(segundos, 1e9)))
        func con(_ a: String, _ resto: Int, _ u: String) -> String { resto > 0 ? "\(a) \(resto) \(u)" : a }
        switch s {
        case ..<60: return "\(s) s"
        case ..<3600: return "\(s / 60) min"
        case ..<86_400: return con("\(s / 3600) h", s % 3600 / 60, "min")
        default: return con("\(s / 86_400) d", s % 86_400 / 3600, "h")
        }
    }

    /// A measured time, or a dash: «820 ms», «3,2 s».
    static func medido(_ ms: Double?) -> String { ms.map { Pasos.duracion(UInt32(max(0, min($0, 1e9)))) } ?? "—" }

    /// «voz → voz y texto»: how it talks to Fogar and how Fogar answers.
    static func modos(_ s: EstadoSistema.Sesion) -> String? { modos(entra: s.input_mode, sale: s.output_mode) }

    static func modos(entra: String?, sale: [String]?) -> String? {
        func m(_ x: String) -> String? { ["audio": "voz", "text": "texto", "status": "avisos"][x] }
        let salida = (sale ?? []).compactMap(m)
        guard let entra = entra.flatMap(m) else { return nil }
        return salida.isEmpty ? entra : "\(entra) → \(enumerar(salida))"
    }

    /// No device to draw: `n` is how many the gateway counts, `nil` when it does not say.
    static func sinConectados(_ n: Int?) -> String {
        switch n {
        case nil: "El gateway no ha dicho quién está conectado."
        case 0?: "Nadie conectado. Aquí aparecen la tele, los altavoces y el resto de dispositivos mientras tengan una sesión abierta."
        default: "Tu cuenta puede ver cuántos hay, pero no cuáles son."
        }
    }

    static func ahora(_ s: EstadoSistema.Sesion) -> String {
        s.trabaja ? s.turn?.kind == "push" ? "Fogar habla" : "Fogar contesta" : "En espera"
    }

    /// How long the turn has been open.
    static func lleva(_ s: EstadoSistema.Sesion) -> String? { s.trabaja ? s.turn?.since_s.map(tiempo) : nil }

    /// The row in one sentence, for VoiceOver.
    static func sesionHablada(_ s: EstadoSistema.Sesion) -> String {
        [s.nombre, modos(s)?.replacingOccurrences(of: "→", with: "a"), [ahora(s), lleva(s)].compactMap { $0 }.joined(separator: " desde hace "), s.turn_count.map { $0 == 1 ? "1 turno" : "\($0) turnos" },
         s.last_latencies?.turn_e2e_ms.map { "el último, en \(medido($0))" }, s.age_s.map { "conectado desde hace \(tiempo($0))" }].compactMap { $0 }.joined(separator: ", ")
    }

    struct Tramo: Equatable, Identifiable {
        let id: String
        let desde: String
        let ms: Double
    }

    /// The last turn's three times. Each has its own start: they do not add up.
    static func tramos(_ t: EstadoSistema.Sesion.Tiempos?) -> [Tramo] {
        [("Primera palabra", "desde que se pregunta a OpenClaw", t?.llm_first_token_ms),
         ("Primer sonido", "desde que se pide la voz", t?.tts_first_chunk_ms),
         ("Turno completo", "desde que callas hasta que acaba la voz", t?.turn_e2e_ms)]
            .compactMap { n, d, ms in ms.map { Tramo(id: n, desde: d, ms: max(0, $0)) } }
    }

    // MARK: Since it was turned on

    struct Cifra: Equatable, Identifiable {
        let id: String
        let valor: Int
        var detalle: String?
    }

    static func cifras(_ t: EstadoSistema.Totales?) -> [Cifra] {
        guard let t else { return [] }
        func suma(_ m: [String: Int]?) -> Int { (m ?? [:]).values.reduce(0, +) }
        /// The most repeated reason; the first by code when two tie, so it does not jump.
        func motivo(_ m: [String: Int]?, _ nombres: [String: String], _ otro: String) -> String? {
            (m ?? [:]).filter { $0.value > 0 }.min { ($1.value, $0.key) < ($0.value, $1.key) }.map { "Sobre todo: \(minuscula(nombres[$0.key] ?? otro))" }
        }
        var l: [Cifra] = []
        if let n = t.sessions_opened {
            let c = suma(t.sessions_closed)
            l.append(Cifra(id: n == 1 ? "sesión" : "sesiones", valor: n, detalle: c == 0 ? nil : [c == 1 ? "1 cerrada" : "\(c) cerradas", motivo(t.sessions_closed, cierres, "otro motivo")].compactMap { $0 }.joined(separator: ". ")))
        }
        if let v = t.turns {
            let n = (v.normal ?? 0) + (v.push ?? 0), p = v.push ?? 0
            l.append(Cifra(id: n == 1 ? "turno" : "turnos", valor: n, detalle: p == 0 ? nil : "\(p) de Fogar sin preguntar"))
        }
        if let m = t.handshake_rejected {
            let n = suma(m)
            l.append(Cifra(id: n == 1 ? "conexión rechazada" : "conexiones rechazadas", valor: n, detalle: motivo(m, rechazos, "otro motivo")))
        }
        if let m = t.turn_errors {
            let n = suma(m)
            l.append(Cifra(id: n == 1 ? "turno con error" : "turnos con error", valor: n, detalle: motivo(m, erroresTurno, "OpenClaw rechazó la pregunta")))
        }
        return l
    }

    /// Only the first letter, and not OpenClaw's.
    private static func minuscula(_ s: String) -> String { s.hasPrefix("OpenClaw") ? s : s.prefix(1).lowercased() + s.dropFirst() }

    // The panel's own words (`web/src/lib/labels.ts`).
    private static let cierres = [
        "client_disconnect": "Se fue el dispositivo", "idle_timeout": "Inactividad (5 min)", "slow_client": "Dispositivo lento",
        "revoked": "Acceso retirado", "agent_revoked": "Agente retirado", "scope_revoked": "Permiso retirado",
        "shutdown": "Apagado del gateway", "error": "Error",
    ]
    private static let rechazos = [
        "invalid_key": "Clave no válida o inactiva", "timeout": "Sin mensaje inicial a tiempo", "invalid": "Mensaje inicial no válido",
        "too_large": "Mensaje inicial demasiado grande", "not_text": "Mensaje inicial binario", "agent": "Agente no permitido",
    ]
    private static let erroresTurno = [
        "orchestrator_unavailable": "OpenClaw no está disponible", "orchestrator_send_failed": "No se pudo enviar a OpenClaw",
        "orchestrator_auth_failed": "OpenClaw no puede usar el modelo: revisa su clave",
        "orchestrator_model_unavailable": "El modelo del agente no está disponible",
        "orchestrator_rate_limited": "El modelo está saturado o sin cuota", "orchestrator_timeout": "El modelo tardó demasiado en responder",
        "orchestrator_agent_unavailable": "Este agente ya no está disponible aquí", "orchestrator_disconnected": "OpenClaw se desconectó a mitad",
        "turn_timeout": "OpenClaw dejó de responder", "turn_overflow": "OpenClaw dejó de responder", "turn_cancelled": "Otro dispositivo paró la respuesta",
        "turn_absorbed": "OpenClaw lo juntó con otra respuesta", "internal_error": "Error interno del gateway",
        "orchestrator_not_isolated": "OpenClaw no separa a los agentes entre sí",
        "orchestrator_isolation_unknown": "No se sabe si OpenClaw separa a los agentes entre sí",
        "command_not_permitted": "Era una orden de OpenClaw y esa cuenta no puede darlas",
        "guest_not_allowed": "Un invitado escribió en un chat privado", "conversation_deleting": "El chat se estaba eliminando",
    ]

    // MARK: This Mac's agent

    /// Fogar does not start with the Mac; `nil` when it does, or when it is not known.
    static func noArrancaSolo(_ e: EstadoServicio?) -> String? {
        switch e {
        case .pendienteAprobacion: "Fogar necesita tu permiso para arrancar"
        case .desactivado, .noEncontrado: "Fogar no arranca solo en este Mac"
        case .activo, .noIncluido, nil: nil
        }
    }
}
